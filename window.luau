--!strict
-- linear-todo window half: commands, keychain and the workspaces (one Linear API key plus a
-- team each). Injects the keys into board blocks (secrets are window-only), which then poll
-- and edit Linear.

local Chats = require("./chats")
local Linear = require("./linear")
local Model = require("./model")
local Selftest = require("./selftest")

local P = "linear-todo."
local GROUP = "Linear"
local ICON = "check"
local BLOCK = "linear-todo.board"
local NO_SETUP = "No Linear workspace yet"

-- One Linear workspace (organization), the team its board shows, and whose key it holds.
type Workspace = { orgId: string, orgName: string, orgUrlKey: string, viewerId: string, teamId: string, teamKey: string }

-- Helpers ---------------------------------------------------------------

local function nowSec(): number
	local ok, t = pcall(os.time)
	if ok and type(t) == "number" then
		return t
	end
	return math.floor(tern.now() / 1000)
end

local function kvGet(key: string): any
	local ok, value = pcall(tern.kv.get, key)
	return if ok then value else nil
end

local function kvSet(key: string, value: any): boolean
	local ok = pcall(tern.kv.set, key, value)
	return ok
end

local function trim(s: string): string
	return (string.gsub(s, "^%s+", ""):gsub("%s+$", ""))
end

-- Keychain account `plugin.linear-todo.key.<orgId>`: each workspace has its own key.
local function secretName(orgId: string): string
	return "key." .. orgId
end

local function valid(w: any): boolean
	return type(w) == "table" and type(w.orgId) == "string" and type(w.teamId) == "string"
end

local function workspaces(): { Workspace }
	local out: { Workspace } = {}
	local list = kvGet(P .. "workspaces")
	if type(list) == "table" then
		for _, w in list do
			if valid(w) then
				table.insert(out, w)
			end
		end
	end
	return out
end

-- The workspace the board shows (kv `setup`, which the host half reads).
local function active(): Workspace?
	local s = kvGet(P .. "setup")
	return if valid(s) then s else nil
end

local function label(w: Workspace): string
	return w.orgName .. " · " .. w.teamKey
end

local function interval(): number
	local v = kvGet(P .. "interval")
	if type(v) == "number" and v >= 30 then
		return v
	end
	return 60
end

local function agoText(s: number): string
	if s < 60 then
		return math.max(0, s) .. "s ago"
	elseif s < 3600 then
		return math.floor(s / 60) .. "m ago"
	elseif s < 86400 then
		return math.floor(s / 3600) .. "h ago"
	end
	return math.floor(s / 86400) .. "d ago"
end

-- Board blocks -----------------------------------------------------------

-- `list`: a `cx.session:panes()` result already read.
local function boardPanes(cx: WindowCx, list: { PaneInfo }?): { number }
	local out: { number } = {}
	for _, p in list or cx.session:panes() do
		if p.block == BLOCK then
			table.insert(out, p.pane)
		end
	end
	return out
end

local function send(cx: WindowCx, panes: { number }, ev: { [string]: any })
	for _, pane in panes do
		-- A board that takes no event (still starting, or ended) must not keep it from the others.
		pcall(cx.session.event, cx.session, pane, ev)
	end
end

-- Linked chats -----------------------------------------------------------

type Link = { pane: number, session: string?, cwd: string?, started: boolean? }
type Ended = { at: number, session: string?, cwd: string?, started: boolean?, ident: boolean? }

local function str(v: any): string?
	return if type(v) == "string" and v ~= "" then v else nil
end

local function paneKey(pane: number): string
	return string.format("%.0f", pane)
end

-- kv `links`: Issue id → the omp chat started for or sent that Issue: its pane, its omp session and
-- folder once known, and whether Start opened it (a bare pane number before 0.13.0). Copied key by
-- key: stored tables may be read-only.
local function links(): { [string]: Link }
	local out: { [string]: Link } = {}
	local stored = kvGet(P .. "links")
	if type(stored) == "table" then
		for id, l in stored do
			if type(id) ~= "string" then
				continue
			elseif type(l) == "number" then
				out[id] = { pane = l }
			elseif type(l) == "table" and type(l.pane) == "number" then
				out[id] = { pane = l.pane, session = str(l.session), cwd = str(l.cwd), started = l.started == true or nil }
			end
		end
	end
	return out
end

-- kv `ended`: the chats that closed, by Issue id, or by Issue identifier (`ident`) for a chat the
-- board had not linked itself.
local function endedChats(): { [string]: Ended }
	local out: { [string]: Ended } = {}
	local stored = kvGet(P .. "ended")
	if type(stored) == "table" then
		for key, e in stored do
			if type(key) == "string" and type(e) == "table" and type(e.at) == "number" then
				out[key] = { at = e.at, session = str(e.session), cwd = str(e.cwd), started = e.started == true or nil, ident = e.ident == true or nil }
			end
		end
	end
	return out
end

-- kv `marks`: pane → "failed" (its last turn failed) or "seen" (you looked at it since its turn
-- ended). Tern's own alert flag stays set after a look, so the look is kept here.
-- shortcut: a mark whose pane closed while the plugin reloaded stays (a few bytes); prune by age if it matters.
local function marks(): { [string]: string }
	local out: { [string]: string } = {}
	local stored = kvGet(P .. "marks")
	if type(stored) == "table" then
		for k, v in stored do
			if type(k) == "string" and (v == "failed" or v == "seen") then
				out[k] = v
			end
		end
	end
	return out
end

-- kv `unlinked`: pane → the Issue identifiers its chat was unlinked from ("Unlink chat"), which it
-- no longer names by its title or first message. Pruned once the pane is gone, like `marks`.
local function unlinked(): { [string]: { [string]: boolean } }
	local out: { [string]: { [string]: boolean } } = {}
	local stored = kvGet(P .. "unlinked")
	if type(stored) == "table" then
		for k, set in stored do
			if type(k) == "string" and type(set) == "table" then
				local copy: { [string]: boolean } = {}
				for ident, v in set do
					if type(ident) == "string" and v == true then
						copy[ident] = true
					end
				end
				out[k] = copy
			end
		end
	end
	return out
end

-- What this window VM knows of panes: it saw them alive, since when it misses them, that they
-- closed, and their omp session (`tern inspect`, local panes only).
local seenAlive: { [number]: boolean } = {}
local missingAt: { [number]: number } = {}
local closedPanes: { [number]: boolean } = {}
local paneSession: { [number]: string } = {}
local sessionTries: { [number]: number } = {}
local inspecting, inspectAt, firstLook = false, -math.huge, true

-- Reads the omp session of every local pane when a linked chat lacks one, on the first tick of
-- this VM and every minute, so a link's session follows its pane. On the first look a link whose
-- pane runs another session is closed: the pane id went to a different chat (Model.linkCheck).
local function resolveSessions(want: { number })
	local now = tern.now()
	local need = firstLook or (#want > 0 and now - inspectAt >= 60000)
	for _, pane in want do
		if not paneSession[pane] and (sessionTries[pane] or 0) < 3 then
			need = true
		end
	end
	if not need or inspecting or now - inspectAt < 5000 then
		return
	end
	inspecting, inspectAt = true, now
	for _, pane in want do
		if not paneSession[pane] then
			sessionTries[pane] = (sessionTries[pane] or 0) + 1
		end
	end
	local ok = pcall(tern.process.run, { "tern", "inspect", "--json" }, { timeout_ms = 5000 }, function(res: any)
		inspecting = false
		local decoded: any = if res.status == 0 then select(2, pcall(tern.json.decode, res.stdout)) else nil
		if type(decoded) ~= "table" or type(decoded.panes) ~= "table" then
			return
		end
		local current: { [number]: string } = {}
		for _, p in decoded.panes do
			local id = if type(p) == "table" and type(p.pane) == "number" then Model.sessionId(p.omp_session_file) else nil
			if id then
				current[p.pane] = id
				paneSession[p.pane] = id
			end
		end
		local first = firstLook
		firstLook = false
		local map, ended = links(), endedChats()
		local changed, closed = false, false
		for id, l in map do
			local step = Model.linkCheck(l.session, current[l.pane], first)
			if step == "closed" then
				ended[id] = { at = nowSec(), session = l.session, cwd = l.cwd, started = l.started }
				map[id], changed, closed = nil, true, true
			elseif step == "update" then
				l.session, changed = current[l.pane], true
			end
		end
		if changed then
			kvSet(P .. "links", map)
		end
		if closed then
			kvSet(P .. "ended", ended)
		end
	end)
	if not ok then
		inspecting = false
	end
end

-- Chats the board did not link, by pane: what their first message said they are about, and the
-- identifiers and folder they had on the last tick (to note their closing).
local firstMessage: { [number]: { idents: { string }, done: boolean, at: number } } = {}
local wasAdopted: { [number]: { idents: { string }, cwd: string? } } = {}
local readBudget = 0

-- The Issue identifiers chat `a` is about (Model.chatIdents). Its first message is read once, on a
-- timer tick (`deep`), at most `readBudget` chats per tick; a chat still empty is read again after 5 s.
local function identsOf(cx: WindowCx, a: AgentBlock, tabName: string?, title: string?, deep: boolean): { string }
	local named = Model.chatIdents(tabName, title, nil)
	if #named > 0 then
		return named
	end
	local c = firstMessage[a.pane]
	if not c then
		c = { idents = {}, done = false, at = -math.huge }
		firstMessage[a.pane] = c
	end
	local now = tern.now()
	if not c.done and deep and readBudget > 0 and now - c.at >= 5000 then
		readBudget -= 1
		c.at = now
		local ok, msgs = pcall(cx.agents.transcript, cx.agents, a.pane, { last = 1000 })
		if ok and type(msgs) == "table" then
			for _, m in msgs :: { any } do
				if type(m) == "table" and m.role == "user" and type(m.text) == "string" then
					c.done = true
					-- A chat cut at 1000 messages no longer shows how it began.
					if #(msgs :: { any }) < 1000 then
						c.idents = Model.chatIdents(nil, nil, m.text)
					end
					break
				end
			end
		end
	end
	return c.idents
end

local lastSig, lastSent = "", 0
local lastChats, lastChatsAt = "", -math.huge
-- Each chat pane's last own name (Model.chatName), shown while a command it runs holds the title.
local chatNames: { [number]: string } = {}

-- Sends the boards one row per chat of an Issue ({issue | ident, pane?, state, …}; docs/sync-model.md)
-- when the rows changed, 4 s passed or `force`: the linked chats, the chats that name an Issue
-- themselves, and the closed ones. A link whose pane is gone for good (Model.linkGone) moves to kv
-- `ended`. Runs in a timer and in event handlers (50 ms budget): `deep` (the timer) also reads
-- first messages and omp sessions. Callers pcall it.
local function pushAgents(cx: WindowCx, force: boolean?, deep: boolean?)
	local all = cx.session:panes()
	local boards = boardPanes(cx, all)
	if #boards == 0 then
		return
	end
	local now, nowS = tern.now(), nowSec()
	local info: { [number]: PaneInfo } = {}
	for _, p in all do
		info[p.pane] = p
	end
	local agents: { [number]: AgentBlock } = {}
	for _, a in cx.agents:list() do
		agents[a.pane] = a
	end
	local tabNames: { [number]: string? } = {}
	for _, t in cx.session:tabs() do
		tabNames[t.id] = str(t.name)
	end
	local focused = cx.session:focused()
	local mk, mkChanged = marks(), false
	readBudget = 2

	local list: { { [string]: any } } = {}
	-- Issue ids and identifiers with an open chat.
	local live: { [string]: boolean } = {}
	local function add(key: string, ident: boolean, pane: number)
		local r: { [string]: any } = { pane = pane, state = "exited" }
		if ident then
			r.ident, r.adopted = key, true
		else
			r.issue = key
		end
		local a = agents[pane]
		if a then
			local k = paneKey(pane)
			local p = info[pane]
			local alert = p ~= nil and p.alert == true
			if a.state == "working" and mk[k] then
				mk[k], mkChanged = nil, true
			elseif a.state == "idle" and alert and focused == pane and mk[k] == nil then
				mk[k], mkChanged = "seen", true
			end
			r.state = a.state
			r.cwd = str(a.cwd)
			r.failed = (a.state == "idle" and mk[k] == "failed") or nil
			r.unseen = (a.state == "idle" and alert and mk[k] == nil) or nil
			r.error = str((a :: any).delivery_error)
		end
		live[key] = true
		table.insert(list, r)
	end
	-- Whether `pane` is gone for good; a pane in sight is noted as seen.
	local function gone(pane: number): boolean
		if agents[pane] or info[pane] then
			seenAlive[pane], missingAt[pane] = true, nil
			return false
		end
		missingAt[pane] = missingAt[pane] or now
		return Model.linkGone(seenAlive[pane] == true, (now - missingAt[pane]) / 1000, closedPanes[pane] == true)
	end

	local map, mapChanged = links(), false
	local ended, endedChanged = endedChats(), false
	local linked: { [number]: boolean } = {}
	local want: { number } = {}
	for id, l in map do
		linked[l.pane] = true
		if gone(l.pane) then
			ended[id] = { at = nowS, session = l.session or paneSession[l.pane], cwd = l.cwd, started = l.started }
			map[id], mapChanged, endedChanged = nil, true, true
		elseif agents[l.pane] or info[l.pane] then
			add(id, false, l.pane)
			if agents[l.pane] then
				table.insert(want, l.pane)
				if not l.cwd and str(agents[l.pane].cwd) then
					l.cwd, mapChanged = str(agents[l.pane].cwd), true
				end
			end
		end
	end
	local nowAdopted: { [number]: { idents: { string }, cwd: string? } } = {}
	local off, offChanged = unlinked(), false
	-- The chats of no Issue: kv `chats` lists them, the boards do not.
	local loose: { { [string]: any } } = {}
	for pane, a in agents do
		if not linked[pane] then
			gone(pane)
			local p = info[pane]
			local idents = Model.identsLeft(identsOf(cx, a, if p and p.tab then tabNames[p.tab] else nil, if p then str(p.title) else nil, deep == true), off[paneKey(pane)])
			if #idents == 0 then
				table.insert(loose, { pane = pane, state = a.state, cwd = str(a.cwd) })
			else
				nowAdopted[pane] = { idents = idents, cwd = str(a.cwd) }
				table.insert(want, pane)
			end
			for _, ident in idents do
				add(ident, true, pane)
			end
		end
	end
	-- A chat that named an Issue and is no longer listed: closed, or only out of sight for now.
	for pane, was in wasAdopted do
		if not nowAdopted[pane] and not linked[pane] and not agents[pane] then
			if gone(pane) then
				for _, ident in was.idents do
					if not live[ident] then
						ended[ident], endedChanged = { at = nowS, session = paneSession[pane], cwd = was.cwd, ident = true }, true
					end
				end
			else
				nowAdopted[pane] = was
			end
		end
	end
	wasAdopted = nowAdopted
	for key, e in ended do
		local age = nowS - e.at
		-- A new chat took the Issue, or the entry is old: 30 days, or a day when it cannot be resumed.
		if live[key] or age > 30 * 86400 or (not e.session and age > 86400) then
			ended[key], endedChanged = nil, true
		else
			local r: { [string]: any } = { state = "exited", ended = e.at, key = key, resume = (Model.resumeCommand("", e.session, false) ~= nil) or nil }
			if e.ident then
				r.ident, r.adopted = key, true
			else
				r.issue = key
			end
			table.insert(list, r)
		end
	end
	for k in mk do
		local pane = tonumber(k)
		if pane and not agents[pane] and not info[pane] and (seenAlive[pane] or closedPanes[pane]) then
			mk[k], mkChanged = nil, true
		end
	end
	for k in off do
		local pane = tonumber(k)
		if pane and not agents[pane] and not info[pane] and (seenAlive[pane] or closedPanes[pane]) then
			off[k], offChanged = nil, true
		end
	end
	if offChanged then
		kvSet(P .. "unlinked", off)
	end
	if mapChanged then
		kvSet(P .. "links", map)
	end
	if endedChanged then
		kvSet(P .. "ended", ended)
	end
	if mkChanged then
		kvSet(P .. "marks", mk)
	end

	local parts: { string } = {}
	for _, r in list do
		table.insert(parts, table.concat({
			r.issue or "", r.ident or "", tostring(r.pane), r.state, r.cwd or "", tostring(r.unseen), tostring(r.failed),
			tostring(r.ended), tostring(r.resume), r.error or "",
		}, ":"))
	end
	table.sort(parts)
	local sig = table.concat(parts, "|")
	if force or sig ~= lastSig or now - lastSent >= 4000 then
		lastSig, lastSent = sig, now
		send(cx, boards, { ev = "action", act = "agents", agents = tern.json.array(list) })
	end
	-- kv `chats`: every open chat for programs outside Tern, written when a row changed and each
	-- minute, so a reader takes an old `at` as "no board is open".
	local rows = table.clone(list)
	table.move(loose, 1, #loose, #rows + 1, rows)
	local titles: { [number]: string } = {}
	for pane, p in info do
		local title = str(p.title)
		chatNames[pane] = Model.chatName(title) or chatNames[pane]
		titles[pane] = (chatNames[pane] or title) :: any
	end
	for pane in chatNames do
		if not info[pane] then
			chatNames[pane] = nil
		end
	end
	local chats = Model.chatExport(rows, kvGet(P .. "ci"), titles)
	local chatParts: { string } = {}
	for _, c in chats do
		table.insert(chatParts, table.concat({ tostring(c.pane), c.kind, c.title or "", c.cwd or "", c.issue or "", c.ident or "" }, ":"))
	end
	local chatSig = table.concat(chatParts, "|")
	if chatSig ~= lastChats or now - lastChatsAt >= 60000 then
		lastChats, lastChatsAt = chatSig, now
		kvSet(P .. "chats", { at = nowS, rows = tern.json.array(chats) })
	end
	if deep then
		resolveSessions(want)
	end
end

-- A turn's end: a failed one is kept (only this event says so), a finished one is unseen again.
tern.on("agent_finished", function(ev: any, cx: WindowCx)
	if #boardPanes(cx) == 0 or type(ev.pane) ~= "number" then
		return
	end
	if ev.result == "failed" or ev.result == "done" then
		local mk = marks()
		local k = paneKey(ev.pane)
		local mark = if ev.result == "failed" then "failed" else nil
		if mk[k] ~= mark then
			mk[k] = mark :: any
			kvSet(P .. "marks", mk)
		end
	end
	pcall(pushAgents, cx)
end)

-- Wake-ups between timer ticks; the push reads the same lists either way.
tern.on("agent_state", function(_ev: any, cx: WindowCx)
	pcall(pushAgents, cx)
end)
tern.on("focus", function(_ev: any, cx: WindowCx)
	pcall(pushAgents, cx)
end)
tern.on("pane_closed", function(ev: any, cx: WindowCx)
	if type(ev.pane) == "number" then
		closedPanes[ev.pane] = true
	end
	pcall(pushAgents, cx)
end)

-- A hand-over is reading the keychain: `answer` waits for it.
local injecting = false
-- The workspace (orgId) the keychain had no key for. The toast said so; `answer` does not ask again.
local missing: string? = nil

-- Hands every workspace's key to every board block, so its switcher needs no round trip. The
-- keys never leave this VM except as the block's in-memory event payload.
local function inject(cx: WindowCx)
	local s = active()
	local panes = boardPanes(cx)
	if not s then
		-- While 0.5's setup awaits its upgrade the board keeps what it shows.
		if kvGet(P .. "legacy") == nil then
			send(cx, panes, { ev = "action", act = "key", value = "" })
		end
		return
	end
	if #panes == 0 then
		return
	end
	local list = workspaces()
	local keys: { [string]: string } = {}
	local function step(i: number, cx2: WindowCx)
		local w = list[i]
		if not w then
			-- Re-read: the board may have switched workspace while the keychain answered.
			injecting = false
			local cur = active()
			local key = cur and keys[cur.orgId]
			if not cur or not key then
				-- A workspace newer than this read gets its own inject.
				if cur and cur.orgId == s.orgId then
					missing = cur.orgId
					cx2:toast("error", "Missing Linear API key for " .. cur.orgName, "Add the workspace again")
					send(cx2, boardPanes(cx2), { ev = "action", act = "nokey" })
				end
				return
			end
			send(cx2, boardPanes(cx2), { ev = "action", act = "key", value = cur.teamId, key = key, keys = keys })
			return
		end
		tern.secrets.get(secretName(w.orgId)):next(function(key, err, cx3)
			if not cx3 then
				injecting = false
				return
			end
			if not err and type(key) == "string" and key ~= "" then
				keys[w.orgId] = key
			end
			step(i + 1, cx3)
		end)
	end
	injecting = true
	step(1, cx)
end

-- Hands the keys to a board that asks: one with a workspace but no key says so in its title
-- (Model.KEY_TITLE), as an event sent while its block starts is dropped.
local function answer(cx: WindowCx)
	local s = active()
	if injecting or (s ~= nil and s.orgId == missing) then
		return
	end
	for _, p in cx.session:panes() do
		if p.block == BLOCK and p.title == Model.KEY_TITLE then
			inject(cx)
			return
		end
	end
end

-- The Issue the Chats board asked for while no board was open: sent once the new board has its key.
local pendingIssue: { id: string, at: number }? = nil

local function deliverIssue(cx: WindowCx)
	local want = pendingIssue
	if not want then
		return
	elseif tern.now() - want.at > 15000 then
		pendingIssue = nil
		return
	end
	for _, p in cx.session:panes() do
		-- Its own title, not a request sentinel (they end in "…"): the block is up and has its key.
		local t = str(p.title)
		if p.block == BLOCK and t and string.sub(t, 1, #"Linear · ") == "Linear · " and string.sub(t, -#"…") ~= "…" then
			pendingIssue = nil
			send(cx, { p.pane }, { ev = "action", act = "open", value = want.id })
			return
		end
	end
end

local sampling = false

-- Once per window VM, every second: the keys for boards that ask, and the chats' states. The timer
-- re-arms first: a tripped budget ends the call past any pcall, and must not end the loop.
local function sample()
	if sampling then
		return
	end
	sampling = true
	local function tick(cx: WindowCx?)
		tern.timer(1000, tick)
		if cx then
			pcall(answer, cx)
			pcall(deliverIssue, cx)
			pcall(pushAgents, cx, false, true)
		end
	end
	tern.timer(1000, tick)
end

-- Makes `w` the board's workspace and hands the boards its key.
local function activate(cx: WindowCx, w: Workspace)
	if not kvSet(P .. "setup", w) then
		cx:toast("error", "Could not switch the Linear workspace")
		return
	end
	missing = nil
	inject(cx)
end

-- Setup -------------------------------------------------------------------

-- Continues a picker/prompt in its fresh cx; errors become toasts.
local function ask(aw: Awaitable<any>, fn: (value: any, cx: WindowCx) -> ())
	aw:next(function(value, err, cx)
		if not cx then
			return
		end
		if err then
			cx:toast("error", "Linear", err)
			return
		end
		local ok, perr = pcall(fn, value, cx)
		if not ok then
			cx:toast("error", "Linear: internal error", tostring(perr))
		end
	end)
end

-- Runs a GraphQL call and continues only on success; failures toast `title`.
local function query(key: string, q: string, title: string, fn: (data: any, cx: WindowCx) -> ())
	Linear.call(key, q, nil, function(data, err, cx)
		if not cx then
			return
		end
		if err then
			cx:toast("error", title, err)
			return
		end
		local ok, perr = pcall(fn, data, cx)
		if not ok then
			cx:toast("error", "Linear: internal error", tostring(perr))
		end
	end)
end

-- Stores the key and the workspace (replacing an earlier one of the same organization), then
-- makes it the board's.
local function save(cx: WindowCx, key: string, viewer: any, team: any)
	local org = viewer.organization
	tern.secrets.set(secretName(org.id), key):next(function(_, err, cx)
		if not cx then
			return
		end
		if err then
			cx:toast("error", "Could not update the keychain", err)
			return
		end
		local w: Workspace = { orgId = org.id, orgName = org.name, orgUrlKey = org.urlKey, viewerId = viewer.id, teamId = team.id, teamKey = team.key }
		local list = workspaces()
		local placed = false
		for i, other in list do
			if other.orgId == w.orgId then
				list[i], placed = w, true
			end
		end
		if not placed then
			table.insert(list, w)
		end
		if not kvSet(P .. "workspaces", tern.json.array(list)) then
			cx:toast("error", "Could not save the Linear workspace")
			return
		end
		cx:toast("success", "Linear: " .. org.name .. " · " .. team.key .. " " .. team.name)
		activate(cx, w)
	end)
end

-- Asks for a team key until it names a team `key` can see; dismissing the prompt stops.
local function askTeam(cx: WindowCx, key: string, viewer: any, prefill: string?)
	query(key, Linear.TEAMS, "Could not load teams", function(data, cx)
		local teams = (data.teams and data.teams.nodes) or {}
		if #teams == 0 then
			cx:toast("error", "No teams visible to this key")
			return
		end
		local function prompt(cx: WindowCx, value: string?)
			ask(cx:prompt({ value = value, placeholder = "Team key, e.g. ENG", icon = "users" }), function(input, cx)
				if type(input) ~= "string" then
					return
				end
				local want = string.upper(trim(input))
				if want == "" then
					return
				end
				local keys: { string } = {}
				for _, t in teams do
					if string.upper(t.key) == want then
						save(cx, key, viewer, t)
						return
					end
					table.insert(keys, t.key)
				end
				table.sort(keys)
				cx:toast("error", "No team " .. want, "Teams: " .. table.concat(keys, ", "))
				prompt(cx, want)
			end)
		end
		prompt(cx, prefill)
	end)
end

-- Adds a workspace from a pasted key; a key of a known workspace replaces its key and team.
local function addWorkspace(cx: WindowCx)
	ask(cx:prompt({ placeholder = "Linear personal API key (lin_api_…)", icon = "key" }), function(input, cx)
		if type(input) ~= "string" then
			return
		end
		local key = trim(input)
		if key == "" then
			return
		end
		query(key, Linear.VIEWER, "Key rejected", function(data, cx)
			local known: string? = nil
			for _, w in workspaces() do
				if w.orgId == data.viewer.organization.id then
					known = w.teamKey
				end
			end
			askTeam(cx, key, data.viewer, known)
		end)
	end)
end

local function switchWorkspace(cx: WindowCx)
	local list = workspaces()
	if #list == 0 then
		cx:toast("info", NO_SETUP, "Run Linear: add workspace")
		return
	end
	local cur = active()
	local items: { PickItem } = {}
	for _, w in list do
		table.insert(items, { label = label(w), detail = w.orgUrlKey, current = cur ~= nil and cur.orgId == w.orgId, ws = w })
	end
	ask(cx:pick({ items = items, placeholder = "Linear workspace", icon = ICON }), function(item, cx)
		if item then
			activate(cx, item.ws)
		end
	end)
end

-- Upgrade from 0.5 (one key `key`, a Setup without its organization) -------------

local upgrading = false

-- Files 0.5's key under its organization. The old team is first parked in kv `legacy`, so
-- neither a failed attempt (retried on the next window start) nor a workspace added
-- meanwhile loses it; nothing old is deleted before the new entries are stored.
local function upgrade(cx: WindowCx)
	local s = kvGet(P .. "setup")
	if type(s) == "table" and type(s.teamId) == "string" and not valid(s) then
		kvSet(P .. "legacy", { teamId = s.teamId, teamKey = s.teamKey })
	end
	local legacy = kvGet(P .. "legacy")
	if upgrading or type(legacy) ~= "table" or type(legacy.teamId) ~= "string" then
		return
	end
	upgrading = true
	local function fail(cx: WindowCx?, title: string, sub: string?)
		upgrading = false
		if cx then
			cx:toast("error", title, sub)
		end
	end
	tern.secrets.get("key"):next(function(key, err, cx)
		if err or type(key) ~= "string" or key == "" then
			-- No old key: nothing to carry over.
			kvSet(P .. "legacy", nil)
			upgrading = false
			if cx then
				inject(cx)
			end
			return
		end
		Linear.call(key, Linear.VIEWER, nil, function(data, qerr, cx)
			if qerr or type(data) ~= "table" or type(data.viewer) ~= "table" then
				fail(cx, "Linear Taskboard: could not upgrade the stored key", qerr)
				return
			end
			local org = data.viewer.organization
			tern.secrets.set(secretName(org.id), key):next(function(_, serr, cx)
				if serr or not cx then
					fail(cx, "Could not update the keychain", serr)
					return
				end
				local w: Workspace = { orgId = org.id, orgName = org.name, orgUrlKey = org.urlKey, viewerId = data.viewer.id, teamId = legacy.teamId, teamKey = legacy.teamKey }
				-- Merge into the list as it is now; a workspace added meanwhile wins over the old one.
				local list = workspaces()
				local known = false
				for _, other in list do
					if other.orgId == w.orgId then
						known = true
					end
				end
				if not known then
					table.insert(list, w)
				end
				if not kvSet(P .. "workspaces", tern.json.array(list)) or (not active() and not kvSet(P .. "setup", w)) then
					fail(cx, "Could not save the Linear workspace")
					return
				end
				kvSet(P .. "legacy", nil)
				kvSet(P .. "cache", nil)
				tern.secrets.set("key", nil)
				upgrading = false
				inject(cx)
			end)
		end)
	end)
end

-- "Send to chat" targets: Carly, then every open agent chat ({pane, label, meta, icon, state}),
-- named as Tern's tab list names them (Model.chatRow).
local function chatList(cx: WindowCx): { { [string]: any } }
	local tabNames: { [number]: string } = {}
	for _, t in cx.session:tabs() do
		tabNames[t.id] = t.name or ""
	end
	local panes: { [number]: PaneInfo } = {}
	for _, p in cx.session:panes() do
		panes[p.pane] = p
	end
	local out: { { [string]: any } } = { { pane = "carly", label = "Carly", icon = "tile-carly" } }
	-- Unknown optional fields are tern.json.null.
	local function str(v: any): string?
		return if type(v) == "string" then v else nil
	end
	local ok, agents = pcall(cx.agents.list, cx.agents)
	if not ok then
		return out
	end
	for _, a in agents :: { AgentBlock } do
		if a.state ~= "exited" then
			local p = panes[a.pane]
			local row: { [string]: any } = Model.chatRow(p and p.tab and tabNames[p.tab], if p then p.title else "", str(a.cwd) or "", str(a.command), str(a.model), a.state)
			row.pane, row.state = a.pane, a.state
			table.insert(out, row)
		end
	end
	return out
end

-- Puts `prompt` into chat `pane` (a pane id, or "carly") and shows it; false when it failed.
local function sendTo(cx: WindowCx, pane: number | string, label: string, prompt: string, quiet: boolean?): boolean
	local ok, err = pcall(function()
		if pane == "carly" then
			cx:ask_carly(prompt)
		else
			cx.agents:ask(pane :: number, prompt)
		end
	end)
	if not ok then
		cx:toast("error", "Could not send to " .. label, tostring(err))
		return false
	end
	-- Carly's own panel opens on ask_carly; an agent pane needs revealing.
	if pane ~= "carly" and not quiet then
		pcall(function()
			cx.layout:focus(pane :: number)
		end)
		cx:toast("success", "Sent to " .. label)
	end
	return true
end

-- Stores the Issue → chat links (kv `links`) and tells the boards at once.
local function link(cx: WindowCx, map: { [string]: Link })
	kvSet(P .. "links", map)
	pcall(pushAgents, cx, true)
end

-- Moves chats `panes` into the Tern session of the board's Linear workspace (Model.sessionFor), each
-- in a tab of its own, creating the session when there is none. An auto-started chat (`auto`) does
-- not take the view: the focus returns to `prev`. A chat that cannot move stays where it opened.
local function place(cx: WindowCx, panes: { number }, auto: boolean, prev: number?)
	local w = active()
	if not w or #panes == 0 then
		return
	end
	local ok, err = pcall(function()
		local sessions: any = (cx :: any).sessions
		local target = Model.sessionFor(sessions:list(), w.orgName, w.orgUrlKey, w.teamKey)
		-- A new session comes with a tab of its own, closed once a chat is in (an empty session goes away).
		local spare: { number } = {}
		if not target then
			local home = sessions:current()
			target = sessions:create({ name = w.orgName }).id
			for _, t in cx.session:tabs() do
				if (t :: any).session == target then
					table.insert(spare, (t :: any).pane)
				end
			end
			sessions:switch(home.id)
		end
		local sessionOf: { [number]: number } = {}
		for _, t in cx.session:tabs() do
			sessionOf[t.id] = (t :: any).session
		end
		for _, pane in panes do
			local tab = cx.session:tab_of(pane)
			if tab == nil or sessionOf[tab] ~= target then
				local moved, why = (cx.layout :: any):move_to_new_tab(pane, target, { focus = not auto })
				if not moved then
					error(why or "the session did not take it", 0)
				end
			end
		end
		for _, pane in spare do
			cx.layout:close(pane)
		end
	end)
	if not ok then
		cx:toast("info", "The chat stayed in this session", tostring(err))
	end
	if auto and prev then
		pcall(cx.layout.focus, cx.layout, prev)
	end
end

-- Opens the closed chat kv `ended` holds under `key` again, in a new tab on its omp session, and
-- links it to its Issue (a chat known by identifier links itself again by its first message).
local function resume(cx: WindowCx, key: string)
	local ended = endedChats()
	local e = ended[key]
	local command = if e then Model.resumeCommand(tern.plugin.dir, e.session, e.started) else nil
	if not e or not command then
		cx:toast("error", "That chat is closed")
		return
	end
	local ok, pane = pcall((cx.layout :: any).new_tab, cx.layout, { cwd = e.cwd, command = command })
	if not ok or type(pane) ~= "number" then
		cx:toast("error", "Could not resume the chat", if ok then nil else tostring(pane))
		return
	end
	ended[key] = nil
	kvSet(P .. "ended", ended)
	place(cx, { pane }, false, nil)
	local map = links()
	if not e.ident then
		map[key] = { pane = pane, session = e.session, cwd = e.cwd, started = e.started }
	end
	link(cx, map)
end

-- "Unlink chat": forgets Issue `u.issue`'s chat, open or closed: its link, its closed chats (kv
-- `ended`, by Issue id, identifier `u.ident` and `u.key`) and, for an open chat in `u.pane`, that
-- it names the Issue (kv `unlinked`). The chat itself is left as it is.
local function unlink(cx: WindowCx, u: any)
	local map, ended = links(), endedChats()
	local function drop(key: any)
		if type(key) == "string" then
			map[key], ended[key] = nil, nil
		end
	end
	drop(u.issue)
	drop(u.ident)
	drop(u.key)
	kvSet(P .. "ended", ended)
	if type(u.pane) == "number" and type(u.ident) == "string" then
		local off = unlinked()
		local k = paneKey(u.pane)
		off[k] = off[k] or {}
		off[k][u.ident] = true
		kvSet(P .. "unlinked", off)
	end
	link(cx, map)
end

-- The board's "Add workspace…", "Start", "Send to chat" and a linked chat's focus: it sets its
-- title to one of Model's *_TITLE sentinels, the window takes that as the request and
-- acknowledges it (the title reverts), then runs the key prompt, opens an omp chat per kv
-- `start` item, lists the open chats, sends kv `send` to one of them, or focuses kv `focus`.
tern.on("title", function(ev: TitleEvent, cx: WindowCx)
	local t = ev.title
	if t ~= Model.ADD_TITLE and t ~= Model.START_TITLE and t ~= Model.CHATS_TITLE and t ~= Model.SEND_TITLE and t ~= Model.FOCUS_TITLE then
		return
	end
	local panes = boardPanes(cx)
	if not table.find(panes, ev.pane) then
		return
	end
	if t == Model.ADD_TITLE then
		send(cx, panes, { ev = "action", act = "ws-added" })
		addWorkspace(cx)
		return
	elseif t == Model.CHATS_TITLE then
		send(cx, panes, { ev = "action", act = "chats", chats = chatList(cx) })
		return
	elseif t == Model.SEND_TITLE then
		send(cx, panes, { ev = "action", act = "sent" })
		local s = kvGet(P .. "send")
		kvSet(P .. "send", nil)
		if type(s) == "table" and type(s.prompt) == "string" and (type(s.pane) == "number" or s.pane == "carly") then
			if sendTo(cx, s.pane, tostring(s.label), s.prompt, s.quiet == true) and type(s.pane) == "number" and type(s.ids) == "table" then
				local map = links()
				for _, id in s.ids do
					local old = if type(id) == "string" then map[id] else nil
					if type(id) == "string" and not (old and old.pane == s.pane) then
						map[id] = { pane = s.pane }
					end
				end
				link(cx, map)
			end
		end
		return
	elseif t == Model.FOCUS_TITLE then
		send(cx, panes, { ev = "action", act = "focused" })
		-- {pane} focuses an open chat (a bare number from a board loaded before 0.13.0), {resume} opens a closed one again.
		local req = kvGet(P .. "focus")
		kvSet(P .. "focus", nil)
		local pane = if type(req) == "table" then req.pane else req
		if type(pane) == "number" then
			if not pcall(cx.layout.focus, cx.layout, pane) then
				cx:toast("error", "That chat is closed")
			end
		elseif type(req) == "table" and type(req.resume) == "string" then
			resume(cx, req.resume)
		elseif type(req) == "table" and type(req.unlink) == "table" then
			unlink(cx, req.unlink)
		elseif type(req) == "table" and req.chats == true then
			Chats.open(cx, "tab")
		end
		return
	end
	send(cx, panes, { ev = "action", act = "started" })
	local items = kvGet(P .. "start")
	kvSet(P .. "start", nil)
	if type(items) ~= "table" then
		return
	end
	local boardCwd = "~"
	for _, p in cx.session:panes() do
		if p.pane == ev.pane and p.cwd and p.cwd ~= "" then
			boardCwd = p.cwd
		end
	end
	local prev = cx.session:focused()
	local map = links()
	local opened: { number } = {}
	local auto = false
	-- Each in its own tab, not a split of the board's tab, so it shows in the tab list.
	for _, item in items do
		if type(item) == "table" and type(item.prompt) == "string" and type(item.issueId) == "string" then
			local cwd = if type(item.cwd) == "string" and item.cwd ~= "" then item.cwd else boardCwd
			local command = Model.startCommand(tern.plugin.dir, item.model, item.thinking)
			local ok, pane = pcall(cx.agents.start, cx.agents, { prompt = item.prompt, cwd = cwd, command = command, how = "tab" })
			if not ok then
				cx:toast("error", "Could not start omp", tostring(pane))
				break
			end
			map[item.issueId] = { pane = pane, cwd = if cwd ~= "~" then cwd else nil, started = true }
			table.insert(opened, pane)
			auto = auto or item.auto == true
		end
	end
	if #opened > 0 then
		place(cx, opened, auto, prev)
		link(cx, map)
	end
end)

local function start(cx: WindowCx)
	upgrade(cx)
	inject(cx)
	sample()
end

tern.on("window_start", start)

-- Reloading into an existing window does not deliver window_start.
tern.timer(300, function(cx)
	if cx then
		start(cx)
	end
end)

-- Commands ----------------------------------------------------------------

local function changeInterval(cx: WindowCx)
	ask(cx:prompt({ value = tostring(interval()), placeholder = "Poll interval in seconds (≥ 30)", icon = "clock" }), function(input, cx)
		if type(input) ~= "string" then
			return
		end
		local n = tonumber(trim(input))
		if not n or n ~= math.floor(n) or n < 30 then
			cx:toast("error", "Interval must be ≥ 30 seconds")
			return
		end
		kvSet(P .. "interval", n)
		cx:toast("success", "Linear sync every " .. n .. " s")
	end)
end

local function slotsText(n: number): string
	return n .. (if n == 1 then " slot" else " slots")
end

local function toggleAuto(cx: WindowCx)
	local a = Model.autoSettings(kvGet(P .. "auto"))
	a.on = not a.on
	kvSet(P .. "auto", { on = a.on, max = a.max })
	cx:toast("success", if a.on then "Auto-start on · " .. slotsText(a.max) else "Auto-start off")
	send(cx, boardPanes(cx), { ev = "action", act = "auto-changed" })
end

local function changeSlots(cx: WindowCx)
	local a = Model.autoSettings(kvGet(P .. "auto"))
	local hint = "Chats auto-start may run at once (1–" .. Model.AUTO_MAX .. ")"
	ask(cx:prompt({ value = tostring(a.max), placeholder = hint, icon = "clock" }), function(input, cx)
		if type(input) ~= "string" then
			return
		end
		local n = tonumber(trim(input))
		if not n or n ~= math.floor(n) or n < 1 or n > Model.AUTO_MAX then
			cx:toast("error", "Slots must be 1–" .. Model.AUTO_MAX)
			return
		end
		kvSet(P .. "auto", { on = a.on, max = n })
		cx:toast("success", "Auto-start " .. slotsText(n))
		send(cx, boardPanes(cx), { ev = "action", act = "auto-changed" })
	end)
end

local function cleanup(cx: WindowCx)
	local panes = boardPanes(cx)
	if #panes == 0 then
		cx:toast("info", "Open the board first: Linear: open board")
		return
	end
	cx.session:event(panes[1], { ev = "action", act = "cleanup" })
	pcall(cx.layout.focus, cx.layout, panes[1])
end

-- `how`: where a new board opens; the Chats board asks for a tab, so the two are not squeezed side by side.
local function openBoard(cx: WindowCx, how: How?)
	local panes = boardPanes(cx)
	if #panes > 0 then
		-- Reveal it: a parked board (Park pane) is otherwise out of sight; focus deals it from the deck.
		cx.layout:focus(panes[1])
		inject(cx)
		cx.session:event(panes[1], { ev = "action", act = "sync" })
		return
	end
	-- The new board asks for its key (Model.KEY_TITLE).
	if not cx:new_block(BLOCK, {}, how or "beside") then
		cx:toast("error", "Could not open the Linear board")
	end
end

-- Chats board ---------------------------------------------------------------

local issueIndex: { [string]: any } = {}
local issueIndexAt = -math.huge

-- Every workspace's cached Issues by id and by identifier.
-- shortcut: re-read every 30 s, so a badge's State can lag a sync by that long; index on the board's sync if it matters.
local function cachedIssues(): { [string]: any }
	local now = tern.now()
	if now - issueIndexAt >= 30000 then
		issueIndex, issueIndexAt = {}, now
		for _, w in workspaces() do
			local c = kvGet(P .. "cache." .. w.teamId)
			for _, i in if type(c) == "table" and type(c.issues) == "table" then c.issues else {} do
				if type(i) == "table" and type(i.id) == "string" and type(i.identifier) == "string" then
					issueIndex[i.id], issueIndex[i.identifier] = i, i
				end
			end
		end
	end
	return issueIndex
end

-- pane → the Issue its chat is about: the linked one, else the first it names (as the boards adopt it).
Chats.issues = function(cx: WindowCx): { [number]: Chats.Issue }
	local out: { [number]: Chats.Issue } = {}
	local cache = cachedIssues()
	local function put(pane: number, key: string)
		local i = cache[key]
		if i then
			local st = if type(i.state) == "table" then i.state else {}
			out[pane] = { ident = i.identifier, id = i.id, teamId = if type(i.team) == "table" then str(i.team.id) else nil, title = str(i.title), state = str(st.name), stype = str(st.type) }
		elseif string.match(key, "^%u[%u%d]*%-%d+$") then
			out[pane] = { ident = key }
		end
	end
	local linked: { [number]: boolean } = {}
	for id, l in links() do
		linked[l.pane] = true
		put(l.pane, id)
	end
	local info: { [number]: PaneInfo } = {}
	for _, p in cx.session:panes() do
		info[p.pane] = p
	end
	local tabNames: { [number]: string? } = {}
	for _, t in cx.session:tabs() do
		tabNames[t.id] = str(t.name)
	end
	local off = unlinked()
	for _, a in cx.agents:list() do
		if not linked[a.pane] then
			local p = info[a.pane]
			local ident = Model.identsLeft(identsOf(cx, a, if p and p.tab then tabNames[p.tab] else nil, if p then str(p.title) else nil, false), off[paneKey(a.pane)])[1]
			if ident then
				put(a.pane, ident)
			end
		end
	end
	return out
end

Chats.openBoard = function(cx: WindowCx)
	openBoard(cx, "tab")
end

Chats.openIssue = function(cx: WindowCx, issue: Chats.Issue)
	local s = active()
	if not issue.id or not s or issue.teamId ~= s.teamId then
		cx:toast("info", issue.ident .. " is not on the board's team", "Linear: switch workspace shows it")
		return
	end
	local panes = boardPanes(cx)
	if #panes == 0 then
		pendingIssue = { id = issue.id, at = tern.now() }
		openBoard(cx, "tab")
		return
	end
	cx.layout:focus(panes[1])
	send(cx, { panes[1] }, { ev = "action", act = "open", value = issue.id })
end

local function syncNow(cx: WindowCx)
	local panes = boardPanes(cx)
	if #panes == 0 then
		cx:toast("info", "Open the board first: Linear: open board")
		return
	end
	send(cx, panes, { ev = "action", act = "sync" })
end

local function status(cx: WindowCx)
	local s = active()
	if not s then
		cx:toast("info", NO_SETUP, "Run Linear: add workspace")
		return
	end
	local st = kvGet(P .. "status")
	if type(st) ~= "table" or type(st.at) ~= "number" then
		cx:toast("info", "Linear · " .. label(s) .. " · never synced")
		return
	end
	local title = "Linear · " .. label(s) .. " · " .. (if st.ok then "OK" else "FAILED") .. " " .. agoText(nowSec() - st.at)
	local sub = (st.issues or 0) .. " issues" .. (if st.error then " · " .. st.error else "")
	cx:toast(if st.ok then "success" else "error", title, sub)
end

local function selftest(cx: WindowCx)
	local passed, failure = Selftest.run()
	kvSet(P .. "selftest", failure or "ok")
	if failure then
		cx:toast("error", "selftest failed", failure)
	else
		cx:toast("success", "selftest: " .. passed .. " passed")
	end
end

tern.command({ id = "open", title = "Linear: open board", group = GROUP, icon = ICON, run = function(cx: WindowCx)
	openBoard(cx)
end })
tern.command({ id = "now", title = "Linear: sync now", group = GROUP, icon = ICON, run = syncNow })
tern.command({ id = "add", title = "Linear: add workspace", group = GROUP, icon = ICON, run = addWorkspace })
tern.command({ id = "switch", title = "Linear: switch workspace", group = GROUP, icon = ICON, run = switchWorkspace })
tern.command({ id = "interval", title = "Linear: poll interval", group = GROUP, icon = ICON, run = changeInterval })
tern.command({ id = "status", title = "Linear: status", group = GROUP, icon = ICON, run = status })
tern.command({ id = "selftest", title = "Linear: self-test", group = GROUP, icon = ICON, run = selftest })
tern.command({ id = "auto", title = "Linear: auto-start on/off", group = GROUP, icon = ICON, run = toggleAuto })
tern.command({ id = "slots", title = "Linear: auto-start slots", group = GROUP, icon = ICON, run = changeSlots })
tern.command({ id = "cleanup", title = "Linear: clean up worktrees", group = GROUP, icon = ICON, run = cleanup })
