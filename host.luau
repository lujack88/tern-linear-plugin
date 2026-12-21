--!strict
-- The Linear board block: every Issue of one team, one column per workflow State, shown as a
-- Kanban or a List View. Every edit writes to Linear at once (optimistic overlay, then
-- reconcile) with one-step undo.
-- The API key arrives from the window half and lives in memory only: never saved, kv'd or logged.

local Linear = require("./linear")
local Model = require("./model")
local Field = require("./field")
local Create = require("./create")
local Detail = require("./detail")
local Cleanup = require("./cleanup")

local ui = tern.ui
local ROLE = "linear-todo."
local UNDO_MS = 10000
local PRIO_NAME = { [0] = "No priority", "Urgent", "High", "Medium", "Low" }

type Overlay = Model.Overlay
type Column = Model.Column
type ViewName = "kanban" | "list" | "tasks"
type Edit = { stateId: string, issueId: string, field: Field.Field }
type Undo = { label: string, at: number, revert: () -> () }
-- A Status/Priority/Assignee/Labels list over `ids` (the create modal's popover on a Draft of its own),
-- and the values it opened with, so a pick is told apart from Esc (`labelIds`: the labels every issue has).
type Choice = { d: Create.Draft, ids: { string }, stateId: string, priority: number, assigneeId: string?, labelIds: { string } }
-- The context menu of issue `id`, acting on `ids`; `cursor` is the highlighted entry, `armed` the
-- first click on Cancel, `choice` the Status/Priority/Assignee list drilled into, `chats` the
-- "Send to chat" list drilled into; `anchor` the node it hangs under when not the issue's row or card;
-- `split` the Start dropdown (a List row's ▾ or a card's ▷): "New chat" or "Send to a session".
type Menu = { id: string, ids: { string }, cursor: number, armed: boolean, choice: Choice?, chats: boolean?, anchor: string?, split: boolean? }
-- A "Send to chat" target from the window half: an agent's pane id or "carly", its title (as the
-- tab list names it), a muted meta line, its Tern icon name and agent state.
type Chat = { pane: any, label: string, meta: string?, icon: string?, state: string? }
-- An Issue's chat (from the window half, the one Model.chatPick shows): its pane (nil once closed),
-- agent state, since when (epoch seconds) it has been in that state, and the window's flags. A closed
-- chat carries `ended`, and `resume` / `key` when its session can be opened again; `also`: the kinds
-- of the Issue's other open chats.
type Agent = {
	pane: number?,
	state: string,
	since: number,
	cwd: string?,
	unseen: boolean?,
	failed: boolean?,
	adopted: boolean?,
	error: string?,
	ended: number?,
	resume: boolean?,
	key: string?,
	also: { string },
}
type State = {
	cx: BlockCx,
	-- Bumped when the team changes or the key is withdrawn: callbacks of an older gen are dropped.
	gen: number,
	-- Bumped whenever the poll chain restarts (also on a new key for the same team).
	poll: number,
	-- Successful writes so far; a fetch that saw one land meanwhile is stale and is redone.
	edits: number,
	-- Fetches started, and the newest one whose answer was applied.
	fetchSeq: number,
	fetchApplied: number,
	teamId: string?,
	key: string?,
	issues: { any },
	states: { any },
	fetchedAt: number?,
	loading: boolean,
	error: string?,
	failures: number,
	overlay: { [string]: Overlay },
	sel: string?,
	lift: string?,
	dropState: string?,
	confirm: string?,
	edit: Edit?,
	undo: Undo?,
	creating: { [string]: { stateId: string, title: string } },
	-- The open "New issue" modal, and the choices it offers (fetched when it opens).
	draft: Create.Draft?,
	-- A modal closed without creating (Esc or a click outside): reopened as it was, like Linear's draft.
	kept: Create.Draft?,
	meta: any?,
	-- Every workspace's API key by organization id (in memory only), and whether the header's
	-- workspace switcher is open.
	keys: { [string]: string },
	switcher: boolean,
	-- "Add workspace…" was picked: the title asks the window half to run its key prompt.
	adding: boolean,
	-- The window half found no API key in the keychain for this workspace.
	noKey: boolean?,
	-- "Start" was clicked: the title asks the window half to open an omp chat on kv `linear-todo.start`.
	starting: boolean,
	-- "Send to chat" was opened: the title asks the window half for `chats` (nil until it answers).
	listing: boolean,
	chats: { Chat }?,
	-- A chat was picked: the title asks the window half to send kv `linear-todo.send`.
	sending: boolean,
	-- The issue opened from the board: Linear's issue view drawn instead of the board, or (dt.card)
	-- the Tasks View's card beside the list.
	detail: Detail.Detail?,
	view: ViewName,
	mine: boolean,
	-- Kanban card size: column width in ch (nil fills the board) and title lines (remembered in kv).
	cardW: number?,
	cardH: number,
	-- Collapsed columns / List groups by State id (remembered in kv).
	folded: { [string]: boolean },
	-- Issues ticked for a bulk edit (not saved), the last one ticked (a Shift-click range starts
	-- there), and the bulk bar's open Status/Priority/Assignee list.
	picked: { [string]: boolean },
	pickAnchor: string?,
	bulk: Choice?,
	-- The context menu a click on an issue opens.
	menu: Menu?,
	-- Tasks View: the linked chat of each issue by id, the inline add field and whether it has the
	-- caret, which of the Backlog/Done groups are unfolded, and omp's chat models (nil until loaded).
	agents: { [string]: Agent },
	add: Field.Field,
	addFocus: boolean,
	-- The header's search field: only Issues whose identifier or title match it show (not saved).
	search: Field.Field,
	searchFocus: boolean,
	groupsOpen: { backlog: boolean, done: boolean },
	models: { any }?,
	modelsLoading: boolean,
	-- A chat to open was put in kv `linear-todo.focus` ({pane} to focus, {resume} to reopen a closed
	-- one): the title asks the window half (Model.FOCUS_TITLE).
	focusing: boolean,
	-- The worktree clean-up, drawn in place of the board while open.
	cleanup: Cleanup.Cleanup?,
	-- The window half reported the linked chats at least once (slots are unknown before), and when it
	-- last did (epoch seconds; older than Model.AGENTS_TTL, the board forgets them).
	agentsSeen: boolean,
	agentsAt: number?,
	-- The header's chat filter: only Issues whose chat is of this kind (not saved).
	chatFilter: string?,
	-- The last budget check (`omp usage`), and whether one runs now.
	budget: { at: number, blocked: boolean, reason: string? }?,
	budgetLoading: boolean,
	-- When the last auto-start was handed over (epoch seconds).
	autoAt: number?,
	-- The CI watch: the last PR read per Issue id, and kv `linear-todo.ci`.
	ciAt: { [string]: number },
	ci: { [string]: Model.CiEntry },
	-- Issues whose PR the CI watch last saw merged or closed: their chats hold no auto-start slot.
	prDone: { [string]: boolean },
	-- Issues whose PR the CI watch last saw open and stackable (Model.stackable).
	prOpen: { [string]: boolean },
}

local function nowSec(): number
	local ok, t = pcall(os.time)
	if ok and type(t) == "number" then
		return t
	end
	return math.floor(tern.now() / 1000)
end

local function alive(pane: number): boolean
	local ok, panes = pcall(tern.pane.list)
	if not ok then
		return true
	end
	for _, p in panes do
		if p.pane == pane then
			return true
		end
	end
	return false
end

-- kv raises on read/write errors; the board must not stop syncing over one (the window half guards the same way).
local function kvGet(key: string): any
	local ok, value = pcall(tern.kv.get, key)
	return if ok then value else nil
end

local function kvSet(key: string, value: any)
	pcall(tern.kv.set, key, value)
end

-- The Setup written by the window half, read fresh from kv.
local function setupOf(): any
	local s = kvGet("linear-todo.setup")
	return if type(s) == "table" and type(s.teamId) == "string" then s else nil
end

-- Every workspace the window half added, in the order they were added.
local function workspaces(): { any }
	local out = {}
	local list = kvGet("linear-todo.workspaces")
	for _, w in (if type(list) == "table" then list else {}) do
		if type(w) == "table" and type(w.orgId) == "string" and type(w.teamId) == "string" then
			table.insert(out, w)
		end
	end
	return out
end

local function find(state: State, id: string?): (any, number?)
	if not id then
		return nil, nil
	end
	for i, issue in state.issues do
		if issue.id == id then
			return issue, i
		end
	end
	return nil, nil
end

local function upsert(state: State, issue: any)
	local _, i = find(state, issue.id)
	if i then
		state.issues[i] = issue
	else
		table.insert(state.issues, issue)
	end
end

local function remove(state: State, id: string)
	local _, i = find(state, id)
	if i then
		table.remove(state.issues, i)
	end
	state.picked[id] = nil
end

local function saveCache(state: State)
	if state.teamId then
		kvSet("linear-todo.cache." .. state.teamId, {
			teamId = state.teamId,
			states = tern.json.array(state.states),
			issues = tern.json.array(state.issues),
		})
	end
end

-- The cached issues and States of `teamId` (one cache per team, so switching workspaces paints at once).
local function cached(teamId: string): ({ any }, { any })
	local c = kvGet("linear-todo.cache." .. teamId)
	if type(c) == "table" and c.teamId == teamId and type(c.issues) == "table" and type(c.states) == "table" then
		return c.issues, c.states
	end
	return {}, {}
end

-- Drops everything tied to the shown issues (on a team change or disconnect).
local function resetBoard(state: State)
	state.overlay, state.creating, state.draft, state.kept, state.meta, state.detail = {}, {}, nil, nil, nil, nil
	state.sel, state.lift, state.dropState, state.confirm, state.edit, state.undo = nil, nil, nil, nil, nil, nil
	state.error, state.failures, state.loading, state.fetchedAt = nil, 0, false, nil
	state.picked, state.pickAnchor, state.bulk, state.menu = {}, nil, nil, nil
end

-- An Issue's chat kind: "blocked" while the CI watch holds it, else its chat's; nil without either.
local function chatKind(state: State, id: string): string?
	local ci = state.ci[id]
	if ci and ci.blocked then
		return "blocked"
	end
	local a = state.agents[id]
	return if a then Model.agentKind(a.state, a.unseen, a.failed) or "stopped" else nil
end

-- Issue id → chat kind, for this board's Issues that have one.
local function chatKinds(state: State): { [string]: string }
	local out: { [string]: string } = {}
	for _, issue in state.issues do
		local k = chatKind(state, issue.id)
		if k then
			out[issue.id] = k
		end
	end
	return out
end

-- How every view shows Issue `id`'s chat: its kind, the line (`+n` for its other open chats), the
-- tooltip, and whether a click opens it (focuses its pane, or resumes its closed session).
type ChatView = { kind: string, text: string, tip: string, open: boolean }
local function chatOf(state: State, id: string): ChatView?
	local ci, a = state.ci[id], state.agents[id]
	local blocked = ci and ci.blocked
	local open = a ~= nil and (a.pane ~= nil or (a.resume == true and a.key ~= nil))
	local kind: string, text: string, tip: string
	if blocked then
		kind, text, tip = "blocked", Model.blockedLine(blocked), blocked
	elseif a then
		local now = nowSec()
		kind = Model.agentKind(a.state, a.unseen, a.failed) or "stopped"
		text = Model.agentLine(kind, now - a.since, a.resume) or ""
		if a.error then
			tip = "Prompt not delivered: " .. a.error
		elseif a.ended then
			local ok, iso = pcall(os.date, "!%Y-%m-%dT%H:%M:%SZ", a.ended)
			local age = if ok then Model.ago(iso, now) else ""
			tip = "Chat closed" .. (if age ~= "" then " " .. age else "") .. (if open then ", click to resume" else "")
		else
			tip = "Open the chat"
		end
	else
		return nil
	end
	if a and #a.also > 0 then
		local labels: { string } = {}
		for _, k in a.also do
			table.insert(labels, Model.chatLabel(k) or k)
		end
		text ..= " +" .. #a.also
		tip ..= " · Also: " .. table.concat(labels, ", ")
	end
	return { kind = kind, text = text, tip = tip, open = open }
end

-- What the issue view and the card offer for Issue `id`'s chat: "open" (a live pane), "resume" (a
-- closed chat whose session can be opened again) or nil.
local function chatState(state: State, id: string): string?
	local a = state.agents[id]
	if a and a.pane and a.state ~= "exited" then
		return "open"
	end
	return if a and not a.pane and a.resume and a.key then "resume" else nil
end

-- The board's columns after Mine, the search and, unless `all`, the header's chat filter.
local function columnsOf(state: State, all: boolean?): { Column }
	local s = if state.mine then setupOf() else nil
	local f = state.chatFilter
	local only: { [string]: boolean }? = nil
	if f and not all then
		local ids: { [string]: boolean } = {}
		for id, k in chatKinds(state) do
			if k == f then
				ids[id] = true
			end
		end
		only = ids
	end
	local q = state.search.text
	return Model.columns(state.issues, state.states, state.overlay, { mine = s and s.viewerId, only = only, query = if string.find(q, "%S") then q else nil })
end

-- The State an issue is shown in, overlay included.
local function stateIdOf(state: State, id: string?): string?
	local issue = find(state, id)
	return if issue then Model.effective(issue, state.overlay) else nil
end

local function visible(cols: { Column }, id: string?): boolean
	for _, col in cols do
		for _, issue in col.issues do
			if issue.id == id then
				return true
			end
		end
	end
	return false
end

-- The first State of type `stype` in board order (Linear's position), or nil.
local function firstState(state: State, stype: string): string?
	for _, s in Model.visibleStates(state.states) do
		if s.type == stype then
			return s.id
		end
	end
	return nil
end

-- The Tasks View's rows top to bottom: the open issues, then Backlog and Done while unfolded.
local function taskOrder(state: State): { any }
	local g = Model.taskGroups(columnsOf(state))
	local out = table.clone(g.open)
	if state.groupsOpen.backlog then
		table.move(g.backlog, 1, #g.backlog, #out + 1, out)
	end
	if state.groupsOpen.done then
		table.move(g.done, 1, #g.done, #out + 1, out)
	end
	return out
end

-- kv key of this board's team's recent Start folders (the Tasks View card's Project picks).
local function foldersKey(state: State): string
	return "linear-todo.folders." .. (state.teamId or "")
end

-- The project folders, most likely first: this team's recent Start folders, the folders of chats
-- linked to this board's issues, the board's own.
local function projectFolders(state: State): { string }
	local out: { string } = {}
	local function add(f: any)
		if type(f) == "string" and f ~= "" and not table.find(out, f) then
			table.insert(out, f)
		end
	end
	local saved = kvGet(foldersKey(state))
	for _, f in (if type(saved) == "table" then saved else {}) do
		add(f)
	end
	for id, a in state.agents do
		if find(state, id) then
			add(a.cwd)
		end
	end
	add(state.cx.cwd)
	return out
end

-- Where auto-start opens chats: this team's most recent Start folder, else the folder of a chat
-- linked to one of its issues. Nil until either exists: never the board's own folder.
local function autoFolder(state: State): string?
	local saved = kvGet(foldersKey(state))
	if type(saved) == "table" and type(saved[1]) == "string" and saved[1] ~= "" then
		return saved[1]
	end
	for id, a in state.agents do
		if type(a.cwd) == "string" and a.cwd ~= "" and find(state, id) then
			return a.cwd
		end
	end
	return nil
end

-- Issue `id` waits only for a merge: its PR is open and stackable, and its chat is not working or
-- asking. Such an Issue holds no auto-start slot or lane and blocks no Issue behind it.
-- shortcut: a closed chat's PR is not read again, so its last reading stands until a board reload.
local function handedOver(state: State, id: string): boolean
	local a = state.agents[id]
	return state.prOpen[id] == true and (a == nil or a.state == "idle" or a.state == "exited")
end

-- Issue id → its linked chat's agent state, leaving out chats whose work is over: the Issue is done
-- (its chat may still be tidying up), its PR is merged or closed, or it is handed over.
local function linkedStates(state: State): { [string]: string }
	local out: { [string]: string } = {}
	for id, a in state.agents do
		local issue = find(state, id)
		local stateId = if issue then Model.effective(issue, state.overlay) else nil
		local st = if stateId then Model.stateById(state.states, stateId) else nil
		if not state.prDone[id] and not handedOver(state, id) and not (st and st.type == "completed") then
			out[id] = a.state
		end
	end
	return out
end

-- Forgets the chats when the window half has not reported them for Model.AGENTS_TTL seconds: no
-- badges, and auto-start and the CI watch wait for the next report.
local function expireAgents(state: State)
	if state.agentsSeen and nowSec() - (state.agentsAt or 0) > Model.AGENTS_TTL then
		state.agents, state.agentsSeen = {}, false
	end
end

-- Stores Issue `id`'s CI record (nil deletes it) in memory and kv.
local function setCi(state: State, id: string, entry: Model.CiEntry?)
	state.ci[id] = entry :: any
	kvSet("linear-todo.ci", state.ci)
end

local function cleanupHost(state: State): Cleanup.Host
	local pane = state.cx.pane
	return {
		render = function()
			if alive(pane) then
				state.cx:render()
			end
		end,
		toast = function(kind: string, title: string, body: string?)
			state.cx:toast(kind :: any, title, body)
		end,
		busy = function(branch: string): boolean
			for id, a in state.agents do
				local issue = if a.state == "working" or a.state == "waiting_input" then find(state, id) else nil
				if issue and issue.branchName == branch then
					return true
				end
			end
			return false
		end,
		alive = function(): boolean
			return alive(pane)
		end,
	}
end

local autoTick: (state: State) -> ()
local ciTick: (state: State) -> ()

-- Sync ----------------------------------------------------------------------

-- `after` runs once the fetch finished (not when a newer gen superseded it).
local function fetch(state: State, manual: boolean, after: (() -> ())?)
	local key, teamId = state.key, state.teamId
	if not key or not teamId then
		state.error = "No workspace — run Linear: add workspace"
		state.cx:render()
		return
	end
	state.loading = true
	state.cx:render()
	local g, edits = state.gen, state.edits
	state.fetchSeq += 1
	local seq = state.fetchSeq
	Linear.fetchBoard(key, teamId, function(issues: { any }?, states: { any }?, err: string?)
		if g ~= state.gen or not alive(state.cx.pane) then
			return
		end
		if issues and state.edits ~= edits then
			-- A write landed while this fetch ran, so its pages may predate it: fetch again.
			fetch(state, manual, after)
			return
		end
		local synced = false
		if issues and states and seq < state.fetchApplied then
			-- A fetch started later already answered; this older snapshot would undo it.
		elseif issues and states then
			state.fetchApplied = seq
			synced = true
			state.issues, state.states, state.fetchedAt, state.error, state.failures = issues, states, nowSec(), nil, 0
			saveCache(state)
			kvSet("linear-todo.status", { at = nowSec(), ok = true, issues = #issues })
			if not find(state, state.sel) then
				state.sel = nil
			end
			if not find(state, state.lift) then
				state.lift, state.dropState = nil, nil
			end
			for id in state.picked do
				if not find(state, id) then
					state.picked[id] = nil
				end
			end
			if manual then
				state.cx:toast("success", "Linear synced", #issues .. " issues")
			end
		else
			local msg = err or "unknown error"
			local prev = state.error
			state.error = msg
			state.failures += 1
			kvSet("linear-todo.status", { at = nowSec(), ok = false, error = msg, issues = #state.issues })
			if manual or msg ~= prev then
				state.cx:toast("error", "Linear sync failed", msg)
			end
		end
		state.loading = false
		state.cx:render()
		if after then
			after()
		end
		if synced then
			autoTick(state)
			ciTick(state)
		end
	end)
end

local schedule: (state: State, p: number) -> ()

-- Shows `teamId` with `key` and (re)starts its poll. A new team clears the board; a new key for
-- the same team only restarts the poll, so writes in flight still land on this board.
local function connect(state: State, teamId: string, key: string?)
	if teamId == state.teamId and key == state.key then
		return
	end
	if teamId ~= state.teamId then
		state.teamId = teamId
		state.issues, state.states = cached(teamId)
		resetBoard(state)
		state.gen += 1
	end
	state.key = key
	state.poll += 1
	local p = state.poll
	fetch(state, false, function()
		schedule(state, p)
	end)
end

schedule = function(state: State, p: number)
	local iv = kvGet("linear-todo.interval")
	if type(iv) ~= "number" or iv < 30 then
		iv = 60
	end
	local delay = if state.failures > 0 and Linear.retryable(state.error) then math.min(iv * 2 ^ state.failures, 600) else iv
	tern.timer(delay * 1000, function()
		if p == state.poll and alive(state.cx.pane) and state.key then
			-- The next delay is computed after this fetch, so backoff sees its failure.
			fetch(state, false, function()
				schedule(state, p)
			end)
		end
	end)
end

-- Shows workspace `orgId` (a no-op for the one shown), with the key the window half handed over.
local function switchTo(state: State, orgId: string)
	local s = setupOf()
	if s and s.orgId == orgId then
		return
	end
	for _, w in workspaces() do
		if w.orgId == orgId then
			local key = state.keys[orgId]
			if not key then
				state.cx:toast("error", "No API key for " .. tostring(w.orgName), "Add the workspace again from this menu")
				return
			end
			kvSet("linear-todo.setup", w)
			connect(state, w.teamId, key)
			return
		end
	end
end

-- Mutations -----------------------------------------------------------------

-- Offers `revert` for UNDO_MS; the bar hides itself on the re-render after that.
local function offer(state: State, label: string, revert: () -> ())
	local u: Undo = { label = label, at = tern.now(), revert = revert }
	state.undo = u
	tern.timer(UNDO_MS + 500, function()
		if state.undo == u and alive(state.cx.pane) then
			state.cx:render()
		end
	end)
end

-- Optimistic update: shows `ov` now, writes `input`, then takes Linear's answer.
-- `ov.gone` removes the issue on success; `done` runs after a success, `failed` after a refusal.
local function push(state: State, id: string, ov: Overlay, input: any, verb: string, done: ((issue: any) -> ())?, failed: (() -> ())?)
	local key = state.key
	if not key then
		return
	end
	local g = state.gen
	state.overlay[id] = ov
	state.cx:render()
	Linear.update(key, id, input, function(issue: any?, err: string?)
		if g ~= state.gen or not alive(state.cx.pane) then
			return
		end
		if state.overlay[id] == ov then
			state.overlay[id] = nil
		end
		if not issue then
			state.cx:toast("error", verb .. " failed", err)
			if failed then
				failed()
			end
		else
			if ov.gone then
				remove(state, id)
			else
				upsert(state, issue)
			end
			state.edits += 1
			saveCache(state)
			if done then
				done(issue)
			end
		end
		state.cx:render()
	end)
end

local function move(state: State, id: string, stateId: string)
	local issue = find(state, id)
	local target = Model.stateById(state.states, stateId)
	if not issue or not target or Model.effective(issue, state.overlay) == stateId then
		return
	end
	local ident, prevId = issue.identifier, issue.state.id
	push(state, id, { stateId = stateId }, { stateId = stateId }, "Move", function()
		offer(state, "Moved " .. ident .. " to " .. target.name, function()
			push(state, id, { stateId = prevId }, { stateId = prevId }, "Undo")
		end)
	end)
end

local function rename(state: State, id: string, text: string)
	local title = string.match(text, "^%s*(.-)%s*$") or ""
	local issue = find(state, id)
	if not issue or title == "" then
		return
	end
	local _, shown = Model.effective(issue, state.overlay)
	if title == shown then
		return
	end
	local ident, prev = issue.identifier, issue.title
	push(state, id, { title = title }, { title = title }, "Rename", function()
		offer(state, "Renamed " .. ident, function()
			push(state, id, { title = prev }, { title = prev }, "Undo")
		end)
	end)
end

local function cancel(state: State, id: string)
	local issue = find(state, id)
	if not issue then
		return
	end
	local cancelId = Model.cancelState(state.states)
	if not cancelId then
		state.cx:toast("error", "Cancel failed", "This team has no canceled state")
		return
	end
	local ident, prevId = issue.identifier, issue.state.id
	push(state, id, { gone = true }, { stateId = cancelId }, "Cancel", function()
		offer(state, "Canceled " .. ident, function()
			-- The issue left state.issues; push's success upserts it back.
			push(state, id, { stateId = prevId }, { stateId = prevId }, "Undo")
		end)
	end)
end

-- ✓ / Mark as done: a completed issue goes back to the first unstarted State, the rest to the first completed one.
local function toggleDone(state: State, id: string)
	local st = Model.stateById(state.states, stateIdOf(state, id))
	local to = firstState(state, if st and st.type == "completed" then "unstarted" else "completed")
	if to then
		move(state, id, to)
	end
end

-- Backlog: an issue in the backlog goes to the first unstarted State, the rest to the first backlog one.
local function toggleBacklog(state: State, id: string)
	local st = Model.stateById(state.states, stateIdOf(state, id))
	local back = st ~= nil and st.type == "backlog"
	local to = firstState(state, if back then "unstarted" else "backlog")
	if to then
		move(state, id, to)
	elseif not back then
		state.cx:toast("error", "This team has no Backlog state")
	end
end

-- Editing -------------------------------------------------------------------

-- The node path of a column's item list, from the main region root.
local function listPath(state: State, stateId: string): string
	return "main." .. (if state.view == "list" then "rows" else "board") .. "." .. stateId .. ".list"
end

local function fieldPath(state: State, e: Edit): string
	return listPath(state, stateIdOf(state, e.issueId) or e.stateId) .. "." .. e.issueId .. ".title"
end

local function startEdit(state: State, e: Edit)
	state.edit, state.confirm = e, nil
	state.cx:frame({ { "focus", fieldPath(state, e) .. "_" .. e.field.rev } })
end

local function endEdit(state: State, refocus: boolean)
	state.edit = nil
	if refocus then
		state.cx:frame({ { "focus", tern.json.null } })
	end
end

local function commitEdit(state: State)
	local e = state.edit
	if not e then
		return
	end
	endEdit(state, true)
	rename(state, e.issueId, e.field.text)
end

local function startRename(state: State, id: string)
	local issue = find(state, id)
	if not issue then
		return
	end
	local stateId, title = Model.effective(issue, state.overlay)
	if not stateId then
		return
	end
	local f = Field.new(title, false, 255)
	f.anchor, f.cur = 0, Field.length_of(title)
	state.sel = id
	startEdit(state, { stateId = stateId, issueId = id, field = f })
end

-- Create modal --------------------------------------------------------------

local function ctxOf(state: State): Create.Ctx
	local s = setupOf()
	-- The card's folder choices: the ones Start used (most recent first), then the board's own folder.
	local folders: { string } = {}
	local saved = kvGet(foldersKey(state))
	local list: { any } = if type(saved) == "table" then saved else {}
	for _, f in list do
		if type(f) == "string" and #folders < 8 then
			table.insert(folders, f)
		end
	end
	local cwd = state.cx.cwd
	if type(cwd) == "string" and cwd ~= "" and not table.find(folders, cwd) then
		table.insert(folders, cwd)
	end
	return {
		states = state.states,
		meta = state.meta,
		teamKey = if s then s.teamKey else "",
		teamId = state.teamId or "",
		viewerId = s and s.viewerId,
		models = state.models,
		folders = folders,
	}
end

-- Fetches the property choices (people, labels, projects, cycles, templates) for the modal and
-- the issue view; the last ones stay shown meanwhile.
local function loadMeta(state: State)
	local key, teamId = state.key, state.teamId
	if not key or not teamId then
		return
	end
	local g = state.gen
	Linear.meta(key, teamId, function(meta: any?, err: string?)
		if g ~= state.gen or not alive(state.cx.pane) then
			return
		end
		if meta then
			state.meta = meta
		elseif state.draft or state.detail then
			state.cx:toast("error", "Could not load issue options", err)
		end
		state.cx:render()
	end)
end

-- Opens the "New issue" modal in `stateId`; `template` opens the template list first; `parent`
-- (an issue) makes it a sub-issue of that one.
-- The choices are fetched on every open (templates and people change), the last ones shown meanwhile.
local function openDraft(state: State, stateId: string, template: boolean, parent: any?)
	local s = setupOf()
	local key, teamId = state.key, state.teamId
	if not s or not key or not teamId or s.teamId ~= teamId then
		state.cx:toast("error", "No Linear workspace yet", "Run Linear: add workspace")
		return
	end
	if not Model.stateById(state.states, stateId) then
		return
	end
	if state.edit then
		endEdit(state, false)
	end
	-- A kept draft comes back whole (its own State included).
	local d = state.kept or Create.new(stateId, if state.mine then s.viewerId else nil)
	state.kept, d.pop, d.error = nil, nil, nil
	d.parentId, d.parentIdent = if parent then parent.id else nil, if parent then parent.identifier else nil
	state.draft, state.lift, state.dropState, state.confirm, state.switcher, state.addFocus = d, nil, nil, nil, false, false
	if template then
		Create.openPop(d, "template", state.cx)
	else
		Create.focus(d, "title", state.cx)
	end
	loadMeta(state)
end

-- Closes the modal; `keep` holds on to what was typed for the next open.
local function closeDraft(state: State, keep: boolean)
	local d = state.draft
	state.draft = nil
	if keep and d and (d.title.text ~= "" or d.desc.text ~= "") then
		state.kept = d
	end
	state.cx:frame({ { "focus", tern.json.null } })
end

-- Sends the modal's issue, or `inline` (the Tasks View's add field; `created` gets the new issue).
-- The modal closes at once (or clears for "Create more"); a failure reopens it with the text intact
-- when it was closed.
local function submitDraft(state: State, inline: Create.Draft?, created: ((issue: any) -> ())?)
	local d = inline or state.draft
	local key, teamId = state.key, state.teamId
	if not d or not key or not teamId then
		return
	end
	local input, err = Create.input(d, teamId)
	if not input then
		d.error = err
		return
	end
	local cancelId = Model.cancelState(state.states)
	local g = state.gen
	-- Node keys join into dotted ids, so the placeholder key must not contain ".".
	local tmp = string.format("new-%d", math.floor(tern.now() * 1000))
	state.creating[tmp] = { stateId = d.stateId, title = input.title }
	-- An inline draft has nothing to close: the add field cleared itself.
	if not inline then
		if d.more then
			Create.again(d, state.cx)
		else
			closeDraft(state, false)
		end
	end
	Linear.create(key, input, function(issue: any?, cerr: string?)
		state.creating[tmp] = nil
		if not alive(state.cx.pane) then
			return
		end
		if not issue then
			-- Said even after a team change, so a lost draft never goes unmentioned.
			state.cx:toast("error", "Create failed: " .. input.title, cerr)
			if g == state.gen and not state.draft then
				d.error = cerr
				state.draft = d
			end
		elseif g == state.gen then
			upsert(state, issue)
			state.edits += 1
			saveCache(state)
			-- A sub-issue made from the issue view joins its parent's list there at once.
			local dt = state.detail
			if dt and dt.info and input.parentId == dt.id then
				table.insert(dt.info.children, issue)
			end
			if created then
				created(issue)
			end
			local newId = issue.id
			if cancelId then
				offer(state, "Created " .. issue.identifier, function()
					push(state, newId, { gone = true }, { stateId = cancelId }, "Undo")
				end)
			end
		end
		state.cx:render()
	end)
end

-- Rewrites the draft's description with omp's default model; never logs the prompt or reply.
local function rewriteDraft(state: State, d: Create.Draft)
	if d.rewriting then
		return
	end
	if not string.find(d.title.text, "%S") and not string.find(d.desc.text, "%S") then
		d.error = "Write a title or description first"
		return
	end
	local sent = d.desc.text
	d.rewriting, d.error = true, nil
	state.cx:render()
	local argv = {
		"omp", "-p", "--no-session", "--no-tools", "--no-skills", "--no-rules", "--no-extensions",
		Model.rewritePrompt(d.title.text, sent, (setupOf() or {}).teamKey or ""),
	}
	local ok, err = pcall(tern.process.run, argv, { timeout_ms = 120000 }, function(res: any)
		d.rewriting = false
		-- A late reply for a draft that was created or cleared meanwhile is dropped.
		if not alive(state.cx.pane) or (d ~= state.draft and d ~= state.kept) then
			return
		end
		local text = Model.cleanRewrite(res.stdout or "")
		if res.timed_out then
			d.error = "Rewrite timed out"
		elseif res.status ~= 0 then
			local line = string.match(string.match(res.stderr or "", "^%s*(.-)%s*$") or "", "^[^\r\n]+")
			d.error = "Rewrite failed: " .. (line or ("omp exited " .. tostring(res.status)))
		elseif not text then
			d.error = "Rewrite returned nothing"
		elseif d.desc.text ~= sent then
			d.error = "Description changed while rewriting; try again"
		else
			d.beforeRewrite, d.rewritten = sent, text
			Field.reset(d.desc, text)
		end
		state.cx:render()
	end)
	if not ok then
		d.rewriting = false
		d.error = "Could not start omp: " .. tostring(err)
		state.cx:render()
	end
end

-- The undo step, while it is still offered.
local function fresh(state: State): Undo?
	local u = state.undo
	return if u and tern.now() - u.at <= UNDO_MS then u else nil
end

-- Where `c` creates: the selected issue's column, else the first unstarted one, else the first.
local function defaultColumn(cols: { Column }, selIdx: number?): Column?
	if selIdx then
		return cols[selIdx]
	end
	for _, col in cols do
		if col.state.type == "unstarted" then
			return col
		end
	end
	return cols[1]
end

-- Issue view ----------------------------------------------------------------

-- A write that keeps whatever the issue's pending overlay already shows (a move, a rename).
local function overlayFor(state: State, id: string): Overlay
	local base = state.overlay[id]
	return if base then table.clone(base) else {}
end

-- Loads omp's chat models for the card's model list, once per block run (a failure leaves none).
local function loadModels(state: State)
	if state.models or state.modelsLoading then
		return
	end
	state.modelsLoading = true
	local ok = pcall(tern.process.run, { "omp", "models", "--json" }, { timeout_ms = 20000 }, function(res: any)
		state.modelsLoading = false
		local models: { any } = {}
		local decoded, data = pcall(tern.json.decode, res.stdout or "")
		local rows = if res.status == 0 and decoded and type(data) == "table" then data.models else nil
		for _, m in (if type(rows) == "table" then rows else {}) do
			if type(m) == "table" and m.kind == "chat" and type(m.selector) == "string" then
				table.insert(models, {
					id = m.selector,
					label = if type(m.name) == "string" then m.name else m.selector,
					-- The selector tells apart models of the same name from different providers.
					hint = m.selector,
					thinking = if type(m.thinking) == "table" then m.thinking else nil,
				})
			end
		end
		state.models = models
		if alive(state.cx.pane) then
			state.cx:render()
		end
	end)
	if not ok then
		state.modelsLoading, state.models = false, {}
	end
end

local runDetail: (state: State, dt: Detail.Detail, intent: Detail.Intent) -> ()

-- Opens issue `id` in place of the board, or (`card`) in the Tasks View's card beside the list,
-- and fetches what the view adds (Linear.detail).
local function openDetail(state: State, id: string, card: boolean?)
	local issue = find(state, id)
	local key = state.key
	if not issue or not key then
		return
	end
	if state.edit then
		endEdit(state, false)
	end
	local prev = state.detail
	if prev and prev.card and prev.d.focus then
		-- The card being replaced saves the field the caret was in.
		runDetail(state, prev, prev.d.focus)
	end
	local stateId, title = Model.effective(issue, state.overlay)
	local dt = Detail.new(issue, stateId or issue.state.id, title, card)
	state.detail, state.sel, state.lift, state.dropState, state.confirm, state.switcher, state.menu = dt, id, nil, nil, nil, false, nil
	-- A card opened while typing in the add field (a new issue landed) leaves the caret there.
	if not (card and state.addFocus) then
		state.addFocus = false
		state.cx:frame({ { "focus", tern.json.null } })
	end
	if not state.meta then
		loadMeta(state)
	end
	if card then
		loadModels(state)
	end
	local g = state.gen
	Linear.detail(key, id, function(info: any?, err: string?)
		if g ~= state.gen or state.detail ~= dt or not alive(state.cx.pane) then
			return
		end
		if info then
			dt.info = info
		else
			dt.error = err
		end
		state.cx:render()
	end)
end

-- Closes the issue view or the card; the Tasks View then shows the closed issue's card again.
local function closeDetail(state: State)
	local dt = state.detail
	state.detail, state.menu, state.addFocus = nil, nil, false
	state.cx:frame({ { "focus", tern.json.null } })
	if dt and not dt.card and state.view == "tasks" and visible(columnsOf(state), dt.id) then
		openDetail(state, dt.id, true)
	end
end

-- Most issues one Start or Send to chat takes.
local START_MAX = 10

-- Collects issues `ids` (board order) with their descriptions for a chat message: loads each one
-- the issue view has not, in parallel, and calls `done` once all have answered (a failed one stays
-- nil). `name` names the action in the over-the-cap error; `doing` is the info toast, given
-- "TES-4" or "N issues".
local function describe(state: State, ids: { string }, name: string, doing: (what: string) -> string, done: ({ Model.StartEntry }) -> ())
	local entries: { Model.StartEntry } = {}
	for _, id in ids do
		local issue = find(state, id)
		if issue then
			local stateId, title = Model.effective(issue, state.overlay)
			local st = Model.stateById(state.states, stateId)
			table.insert(entries, { issue = issue, title = title, stateName = st and st.name })
		end
	end
	if #entries == 0 then
		return
	end
	local key = state.key
	if not key or not setupOf() then
		state.cx:toast("error", "No Linear workspace yet", "Run Linear: add workspace")
		return
	end
	if #entries > START_MAX then
		state.cx:toast("error", name .. " takes up to " .. START_MAX .. " issues")
		return
	end
	local waiting = #entries
	local function answered()
		waiting -= 1
		if waiting == 0 then
			done(entries)
		end
	end
	local function descOf(info: any?): string?
		return if not info then nil elseif type(info.description) == "string" then info.description else ""
	end
	state.cx:toast("info", doing(if #entries == 1 then entries[1].issue.identifier else #entries .. " issues"))
	local dt = state.detail
	for _, e in entries do
		if dt and dt.id == e.issue.id and dt.info then
			e.description = descOf(dt.info)
			e.blockers = Model.openBlockers(dt.info.related)
			answered()
		else
			Linear.detail(key, e.issue.id, function(info: any?)
				if alive(state.cx.pane) then
					e.description = descOf(info)
					e.blockers = if info then Model.openBlockers(info.related) else nil
					answered()
				end
			end)
		end
	end
end

-- A fresh copy of kv table `key` ({} when unset): stored tables may be read-only.
local function kvCopy(key: string): { [string]: any }
	local out: { [string]: any } = {}
	local stored = kvGet(key)
	for k, v in (if type(stored) == "table" then stored else {}) do
		out[k] = v
	end
	return out
end

-- Auto-start only: the entries ready for an unattended chat. A not-ready Issue (Model.notReady)
-- waits in kv `linear-todo.autoSkipped` until its `updatedAt` changes; a blocked one waits there
-- BLOCKED_RETRY seconds and is checked again; one whose description didn't load is tried again on
-- a later sync.
local BLOCKED_RETRY = 600
local function readyOnly(state: State, entries: { Model.StartEntry }): { Model.StartEntry }
	local out: { Model.StartEntry } = {}
	local started, skipped = kvCopy("linear-todo.autoStarted"), kvCopy("linear-todo.autoSkipped")
	-- A handed-over blocker no longer blocks: the chat stacks on its PR (the brief's "Before you start").
	local handed: { [string]: boolean } = {}
	for id in state.prOpen do
		local issue = find(state, id)
		if issue and handedOver(state, id) then
			handed[tostring(issue.identifier)] = true
		end
	end
	for _, e in entries do
		local desc = e.description
		local why = if desc then Model.notReady(desc) else nil
		local blockers: { string } = {}
		for _, b in e.blockers or {} do
			if not handed[b] then
				table.insert(blockers, b)
			end
		end
		if desc and not why and #blockers == 0 then
			table.insert(out, e)
			skipped[e.issue.id] = nil
		else
			started[e.issue.id] = nil
			if why then
				skipped[e.issue.id] = e.issue.updatedAt
				state.cx:toast("info", e.issue.identifier .. " not auto-started", why)
			elseif #blockers > 0 then
				-- Toast once per blocked spell, not on every retry.
				if type(skipped[e.issue.id]) ~= "number" then
					state.cx:toast("info", e.issue.identifier .. " waits", "blocked by " .. table.concat(blockers, ", "))
				end
				skipped[e.issue.id] = nowSec() + BLOCKED_RETRY
			end
		end
	end
	kvSet("linear-todo.autoStarted", started)
	kvSet("linear-todo.autoSkipped", skipped)
	return out
end

-- Hands issues `ids` to the window half, which opens one omp chat per issue (Model.START_TITLE)
-- with the card's model, thinking level and folder when `opts` gives them. A manual Start (not
-- `auto`) gives the Issues a fresh CI watch; an auto-start starts only the ready ones.
local function startAgent(state: State, ids: { string }, opts: { model: string?, thinking: string?, cwd: string? }?, auto: boolean?)
	if not auto then
		for _, id in ids do
			if state.ci[id] then
				setCi(state, id, nil)
			end
		end
	end
	describe(state, ids, "Start", function(what)
		return (if auto then "Auto-start: checking " .. what .. "…" elseif #ids > 1 then "Starting " .. what .. " in separate omp chats…" else "Starting " .. what .. " in omp…")
	end, function(entries)
		if auto then
			entries = readyOnly(state, entries)
			if #entries == 0 then
				state.cx:render()
				return
			end
		end
		local items = Model.startPrompts(entries, opts)
		if auto then
			for _, it in items do
				it.auto = true
			end
		end
		kvSet("linear-todo.start", items)
		state.starting = true
		state.cx:render()
	end)
end

autoTick = function(state: State)
	expireAgents(state)
	local settings = Model.autoSettings(kvGet("linear-todo.auto"))
	local s = setupOf()
	-- Start is async: the 20 s gap keeps one batch in flight.
	if not settings.on or not state.key or not s or not state.agentsSeen or state.starting or state.sending or nowSec() - (state.autoAt or 0) < 20 then
		return
	end
	local cwd = autoFolder(state)
	if not cwd then
		return
	end
	local linked = linkedStates(state)
	local free = settings.max - Model.busySlots(linked)
	if free <= 0 then
		return
	end
	local started = kvCopy("linear-todo.autoStarted")
	-- A blocked Issue's wait (an epoch number) is over once that time has passed.
	local skipped = kvCopy("linear-todo.autoSkipped")
	for id, v in skipped do
		if type(v) == "number" and v <= nowSec() then
			skipped[id] = nil
		end
	end
	-- No opts: auto-start ignores the Mine filter.
	local cands = Model.autoCandidates(Model.columns(state.issues, state.states, state.overlay, nil), s.viewerId, started, linked, skipped)
	if #cands == 0 then
		return
	end
	local b = state.budget
	if not b or nowSec() - b.at >= 300 then
		if state.budgetLoading then
			return
		end
		state.budgetLoading = true
		local ok = pcall(tern.process.run, { "omp", "usage", "--json", "-p", "anthropic" }, { timeout_ms = 20000 }, function(res: any)
			state.budgetLoading = false
			if not alive(state.cx.pane) then
				return
			end
			local r = Model.budget(if res.status == 0 then res.stdout else nil, Model.BUDGET_LIMIT)
			state.budget = { at = nowSec(), blocked = r.blocked, reason = r.reason }
			state.cx:render()
			autoTick(state)
		end)
		if not ok then
			state.budgetLoading = false
		end
		return
	end
	if b.blocked then
		state.cx:render()
		return
	end
	local ids: { string } = {}
	for i = 1, math.min(free, #cands) do
		local id = cands[i].id
		started[id] = nowSec()
		table.insert(ids, id)
	end
	-- Marked before starting, so a failed Start never retries in a loop.
	kvSet("linear-todo.autoStarted", started)
	state.autoAt = nowSec()
	startAgent(state, ids, { cwd = cwd }, true)
end

ciTick = function(state: State)
	expireAgents(state)
	-- Without the window half's report, a chat would look absent and its red CI unwatched.
	if not state.agentsSeen then
		return
	end
	local ids: { string } = {}
	for id, a in state.agents do
		-- A chat the board did not start (adopted) is left alone entirely.
		if not a.adopted and (a.state == "idle" or a.state == "exited") then
			table.insert(ids, id)
		end
	end
	for id in state.ci do
		if not state.agents[id] then
			table.insert(ids, id)
		end
	end
	local g, runs = state.gen, 0
	for _, id in ids do
		local issue = find(state, id)
		local a = state.agents[id]
		if runs < 5 and issue and type(issue.branchName) == "string" and issue.branchName ~= "" and nowSec() - (state.ciAt[id] or 0) >= 120 then
			state.ciAt[id] = nowSec()
			runs += 1
			local args = { "gh", "pr", "view", issue.branchName, "--json", "number,url,state,headRefOid,statusCheckRollup,isDraft" }
			local function onPr(res: any)
				if g ~= state.gen or not alive(state.cx.pane) then
					return
				end
				local agent = state.agents[id]
				if agent and agent.adopted then
					return
				end
				local pr = if res.status == 0 then Model.prStatus(res.stdout) else nil
				local done = pr ~= nil and (pr.state == "MERGED" or pr.state == "CLOSED")
				state.prOpen[id] = if Model.stackable(pr) then true else nil
				if (state.prDone[id] == true) ~= done then
					state.prDone[id] = if done then true else nil
					state.cx:render()
				end
				local step = Model.ciStep(state.ci[id], pr, agent and agent.state, Model.CI_ROUNDS)
				local entry = step.entry
				if step.action == "send" then
					local pane = agent and agent.pane
					if not agent or agent.state == "exited" or not pane or state.sending or not pr or not entry then
						-- Nothing stored: the next sync tries again.
						state.ciAt[id] = 0
						return
					end
					setCi(state, id, entry)
					kvSet("linear-todo.send", {
						pane = pane,
						label = issue.identifier,
						prompt = Model.ciPrompt(issue.identifier, pr, entry.rounds, Model.CI_ROUNDS),
						ids = { id },
						quiet = true,
					})
					state.sending = true
					state.cx:render()
				elseif step.action == "block" then
					setCi(state, id, entry)
					state.cx:toast("info", issue.identifier .. " is blocked", step.reason)
					state.cx:render()
				elseif step.action == "clear" then
					setCi(state, id, nil)
					state.cx:render()
				end
			end
			-- The chat's folder first. A chat started outside the repo (the board's own folder) can't
			-- name the PR there, so a failed read falls through to the next project folder.
			local folders = projectFolders(state)
			local at = if a then table.find(folders, a.cwd) else nil
			if at then
				table.insert(folders, 1, table.remove(folders, at) :: string)
			end
			local function view(i: number): boolean
				return (pcall(tern.process.run, args, { cwd = folders[i], timeout_ms = 20000 }, function(res: any)
					if res.status ~= 0 and folders[i + 1] then
						view(i + 1)
					else
						onPr(res)
					end
				end))
			end
			if not view(1) then
				state.ciAt[id] = 0
			end
		end
	end
end

local function closeCleanup(state: State)
	local c = state.cleanup
	if c then
		Cleanup.close(c)
		state.cleanup = nil
	end
end

-- Hands issues `ids` to the window half, which puts them into the open chat `chat` (Model.SEND_TITLE)
-- and links them to it.
local function sendToChat(state: State, ids: { string }, chat: Chat)
	describe(state, ids, "Send to chat", function(what)
		return "Sending " .. what .. " to " .. chat.label .. "…"
	end, function(entries)
		kvSet("linear-todo.send", { pane = chat.pane, label = chat.label, prompt = Model.contextPrompt(entries), ids = ids })
		state.sending = true
		state.cx:render()
	end)
end

-- Asks the window half to focus chat `pane` (Model.FOCUS_TITLE); it answers with "focused".
local function focusPane(state: State, pane: number)
	kvSet("linear-todo.focus", { pane = pane })
	state.focusing = true
end

-- Opens Issue `id`'s chat: focuses its pane, or asks the window half to resume its closed session.
local function openChat(state: State, id: string)
	local a = state.agents[id]
	local pane, key = a and a.pane, a and a.key
	if pane then
		focusPane(state, pane)
	elseif a and a.resume and key then
		kvSet("linear-todo.focus", { resume = key })
		state.focusing = true
	end
end

-- "Unlink chat": asks the window half (with the focus request) to forget Issue `id`'s chat, open
-- or closed. The chat itself stays as it is; the Issue is free for a new chat or auto-start.
local function unlinkChat(state: State, id: string)
	local a, issue = state.agents[id], find(state, id)
	if not a or not issue then
		return
	end
	kvSet("linear-todo.focus", { unlink = { issue = id, ident = issue.identifier, pane = a.pane, key = a.key } })
	state.focusing = true
	state.agents[id] = nil
end

-- j / k: the next or previous issue in the board's own order (the card: the Tasks View's).
local function stepDetail(state: State, dt: Detail.Detail, dir: number)
	local list: { any } = if dt.card then taskOrder(state) else Model.list(columnsOf(state))
	for i, issue in list do
		if issue.id == dt.id then
			local to = list[i + dir]
			if to then
				openDetail(state, to.id, dt.card)
			end
			return
		end
	end
end

local function saveDescription(state: State, dt: Detail.Detail)
	local info = dt.info
	local issue = find(state, dt.id)
	if not info or not issue then
		return
	end
	local text, prev = dt.d.desc.text, if type(info.description) == "string" then info.description else ""
	if text == prev then
		return
	end
	local id, ident = dt.id, issue.identifier
	info.description = text
	push(state, id, overlayFor(state, id), { description = text }, "Description", function()
		offer(state, "Edited the description of " .. ident, function()
			push(state, id, overlayFor(state, id), { description = prev }, "Undo", function()
				info.description = prev
			end)
		end)
	end, function()
		-- Keep what was typed: reopen the editor on it, so leaving it again retries the save.
		info.description = prev
		if state.detail == dt and dt.d.desc.text == text and not dt.d.focus then
			dt.commenting = false
			Create.focus(dt.d, "desc", state.cx)
		end
	end)
end

local function sendComment(state: State, dt: Detail.Detail)
	local key = state.key
	local body = string.match(dt.comment.text, "^%s*(.-)%s*$") or ""
	if not key or body == "" or dt.sending then
		return
	end
	local sent = dt.comment.text
	dt.sending = true
	local g = state.gen
	Linear.comment(key, dt.id, body, function(comment: any?, err: string?)
		dt.sending = false
		if g ~= state.gen or not alive(state.cx.pane) then
			return
		end
		if not comment then
			state.cx:toast("error", "Comment failed", err)
		else
			if dt.info and type(dt.info.comments) == "table" then
				table.insert(dt.info.comments, comment)
			end
			-- Text typed while sending is kept.
			if dt.comment.text == sent then
				Field.reset(dt.comment, "")
			end
		end
		state.cx:render()
	end)
	state.cx:render()
end

-- Writes what a property list changed: a State through `move`, the rest as one update with undo.
local function saveProps(state: State, dt: Detail.Detail, before: any)
	local after = Detail.snapshot(dt.d)
	local issue = find(state, dt.id)
	if not issue then
		return
	end
	if after.stateId ~= before.stateId then
		move(state, dt.id, after.stateId)
	end
	local input, back = Detail.changes(before, after)
	local labels = issue.labels
	if input and input.labelIds and type(labels) == "table" and type(labels.pageInfo) == "table" and labels.pageInfo.hasNextPage then
		-- The board knows only the first 50 labels; writing the list would drop the rest.
		input.labelIds = nil
		local b: any = back
		b.labelIds = nil
		state.cx:toast("error", "Edit this issue's labels in Linear", "It has more than 50, more than the board loads")
		if next(input) == nil then
			input = nil
		end
	end
	if input then
		local id, ident = dt.id, issue.identifier
		push(state, id, overlayFor(state, id), input, "Update", function()
			offer(state, "Updated " .. ident, function()
				push(state, id, overlayFor(state, id), back, "Undo")
			end)
		end)
	end
end

-- Node paths of the card's ⋯ button (its issue menu hangs there) and of the Tasks View's add field.
local CARD_MORE = "main.tasks.card.head.more"
local ADD_FIELD = "main.tasks.left.add.field"
local SEARCH_FIELD = "main.head.search"

-- Carries out what the issue view or the card asked for.
runDetail = function(state: State, dt: Detail.Detail, intent: Detail.Intent)
	if intent == "close" then
		closeDetail(state)
	elseif intent == "title" then
		rename(state, dt.id, dt.d.title.text)
	elseif intent == "desc" then
		saveDescription(state, dt)
	elseif intent == "comment" then
		sendComment(state, dt)
	elseif intent == "next" or intent == "prev" then
		stepDetail(state, dt, if intent == "next" then 1 else -1)
	elseif intent == "undo" then
		local u = fresh(state)
		if u then
			state.undo = nil
			u.revert()
		end
	elseif intent == "start" then
		local d = dt.d
		startAgent(state, { dt.id }, { model = d.model, thinking = d.thinking, cwd = d.cwd })
		local cwd = d.cwd
		if cwd then
			-- The card's folder list: the most recent first, at most 8.
			local folders = { cwd }
			local saved = kvGet(foldersKey(state))
			for _, f in (if type(saved) == "table" then saved else {}) do
				if type(f) == "string" and f ~= cwd and #folders < 8 then
					table.insert(folders, f)
				end
			end
			kvSet(foldersKey(state), folders)
		end
	elseif intent == "chat" then
		openChat(state, dt.id)
	elseif intent == "done" then
		toggleDone(state, dt.id)
	elseif intent == "full" then
		openDetail(state, dt.id)
	elseif intent == "chats" then
		-- Send to chat, hung under the card's Session pill; the window half answers with "chats".
		state.menu = { id = dt.id, ids = { dt.id }, cursor = 1, armed = false, anchor = "main.tasks.card.agent.chat", chats = true }
		state.chats, state.listing = nil, true
	elseif intent == "more" or intent == "split" then
		-- The issue menu (⋯) or the Start dropdown (▾), hung under its button.
		local split = intent == "split"
		state.menu = {
			id = dt.id,
			ids = { dt.id },
			cursor = 1,
			armed = false,
			anchor = if split then "main.tools.split" elseif dt.card then CARD_MORE else "main.head.more",
			split = split,
		}
	elseif intent == "copy" then
		local issue = find(state, dt.id)
		local what = dt.target
		local text = if not issue then nil
			elseif what == "link" then issue.url
			elseif what == "id" then issue.identifier
			else dt.info and dt.info.branchName
		if type(text) == "string" then
			state.cx:copy(text)
			state.cx:toast("success", if what == "link" then "Copied the link to " .. issue.identifier else "Copied " .. text)
		else
			state.cx:toast("error", "Nothing to copy yet", "The issue is still loading")
		end
	elseif intent == "open" then
		-- A sub-issue or related issue: in place when it is on the board, else in Linear.
		local id = dt.target
		if id and find(state, id) then
			openDetail(state, id)
		else
			local url = if id then Detail.urlOf(dt, id) else nil
			if url then
				state.cx:open(url)
			end
		end
	elseif intent == "subissue" then
		local issue, col = find(state, dt.id), defaultColumn(columnsOf(state))
		if issue and col then
			openDraft(state, col.state.id, false, issue)
		end
	end
end

-- R / F2 / Rename: the Tasks View edits the title in the issue's card (opened if need be), the
-- other Views inline.
local function beginRename(state: State, id: string)
	if state.view ~= "tasks" then
		startRename(state, id)
		return
	end
	local dt = state.detail
	if not (dt and dt.card and dt.id == id) then
		openDetail(state, id, true)
		dt = state.detail
	end
	if dt and dt.id == id then
		Create.focus(dt.d, "title", state.cx)
	end
end

-- Selection -----------------------------------------------------------------

-- state.confirm while the bulk bar's "Cancel N?" awaits its second click (issue ids never clash).
local BULK = "bulk"
-- Node path of the bulk bar; its lists hang under its buttons.
local BULK_BAR = "dock.bulk"
-- A list's Draft holds these, for several issues, until Create.choose writes the pick over one of them.
local UNSET_STATE, UNSET_PERSON, UNSET_PRIORITY = "", "?", -1

type BulkKind = "status" | "priority" | "assignee" | "labels"
-- One issue's write in a bulk edit, and what puts it back (`backState`: the State to show meanwhile).
type Step = { id: string, ov: Overlay, input: any, back: any, backState: string? }

local function orNull(v: any): any
	return if v == nil then tern.json.null else v
end

-- The ticked issues the board shows, in its order.
local function pickedIds(state: State): { string }
	local out: { string } = {}
	for _, issue in Model.list(columnsOf(state)) do
		if state.picked[issue.id] then
			table.insert(out, issue.id)
		end
	end
	return out
end

-- Ticks or unticks `id`; `range` ticks every issue from the last one ticked to `id`, in board order.
local function pick(state: State, id: string, range: boolean)
	if not find(state, id) then
		return
	end
	local from = state.pickAnchor
	if range and from then
		for _, r in Model.range(Model.list(columnsOf(state)), from, id) do
			state.picked[r] = true
		end
	elseif state.picked[id] then
		state.picked[id] = nil
	else
		state.picked[id] = true
	end
	state.pickAnchor, state.bulk = id, nil
	if state.confirm == BULK then
		state.confirm = nil
	end
end

local function unpick(state: State)
	state.picked, state.pickAnchor, state.bulk = {}, nil, nil
	if state.confirm == BULK then
		state.confirm = nil
	end
end

-- Writes every step through `push`, then offers one undo for the ones that landed.
local function pushAll(state: State, steps: { Step }, verb: string, did: string)
	local left, landed = #steps, {} :: { Step }
	local function settle()
		left -= 1
		local n = #landed
		if left == 0 and n > 0 then
			offer(state, did .. " " .. n .. (if n == 1 then " issue" else " issues"), function()
				for _, s in landed do
					push(state, s.id, if s.backState then { stateId = s.backState } else overlayFor(state, s.id), s.back, "Undo")
				end
			end)
		end
	end
	for _, s in steps do
		push(state, s.id, s.ov, s.input, verb, function()
			table.insert(landed, s)
			settle()
		end, settle)
	end
end

-- Sets `kind` to `value` (a Create option id: a State id, "0"–"4", a user id or "none") on every
-- issue of `ids` it changes, with one undo for all of them.
local function applyMany(state: State, ids: { string }, kind: BulkKind, value: string)
	local steps: { Step } = {}
	for _, id in ids do
		local issue = find(state, id)
		if not issue then
			continue
		end
		if kind == "status" then
			local prevId = issue.state.id
			if Model.effective(issue, state.overlay) ~= value and Model.stateById(state.states, value) then
				table.insert(steps, { id = id, ov = { stateId = value }, input = { stateId = value }, back = { stateId = prevId }, backState = prevId })
			end
		elseif kind == "priority" then
			local prev, to = if type(issue.priority) == "number" then issue.priority else 0, tonumber(value) or 0
			if prev ~= to then
				table.insert(steps, { id = id, ov = overlayFor(state, id), input = { priority = to }, back = { priority = prev } })
			end
		else
			local prev = if type(issue.assignee) == "table" then issue.assignee.id else nil
			local to = if value == "none" then nil else value
			if prev ~= to then
				table.insert(steps, { id = id, ov = overlayFor(state, id), input = { assigneeId = orNull(to) }, back = { assigneeId = orNull(prev) } })
			end
		end
	end
	pushAll(state, steps, "Update", "Updated")
end

-- An issue's label ids as the board synced them.
local function labelIdsOf(issue: any): { string }
	local out: { string } = {}
	local nodes = issue.labels and issue.labels.nodes
	for _, l in (if type(nodes) == "table" then nodes else {}) do
		if type(l) == "table" and type(l.id) == "string" then
			table.insert(out, l.id)
		end
	end
	return out
end

-- Adds `added` to and takes `removed` off every issue of `ids` that changes, with one undo for all.
-- Adding a label drops the issue's other labels of the same label group, as Linear allows one per group.
local function applyLabels(state: State, ids: { string }, added: { string }, removed: { string })
	local meta = state.meta and state.meta.labels
	local function groupOf(id: string): string?
		for _, l in (if type(meta) == "table" then meta else {}) do
			if l.id == id and type(l.parent) == "table" then
				return l.parent.id
			end
		end
		return nil
	end
	local drop: { [string]: boolean } = {}
	for _, id in removed do
		drop[id] = true
	end
	local addGroups: { [string]: string } = {}
	for _, id in added do
		local g = groupOf(id)
		if g then
			addGroups[g] = id
		end
	end
	local steps: { Step } = {}
	local skipped = 0
	for _, id in ids do
		local issue = find(state, id)
		if not issue then
			continue
		end
		local labels = issue.labels
		if type(labels) == "table" and type(labels.pageInfo) == "table" and labels.pageInfo.hasNextPage then
			-- The board knows only the first 50 labels; writing the list would drop the rest.
			skipped += 1
			continue
		end
		local prev = labelIdsOf(issue)
		local nextIds: { string } = {}
		for _, l in prev do
			local g = groupOf(l)
			if not drop[l] and not (g and addGroups[g] and addGroups[g] ~= l) then
				table.insert(nextIds, l)
			end
		end
		for _, l in added do
			if not table.find(nextIds, l) then
				table.insert(nextIds, l)
			end
		end
		local same = #nextIds == #prev
		for _, l in nextIds do
			same = same and table.find(prev, l) ~= nil
		end
		if not same then
			table.insert(steps, { id = id, ov = overlayFor(state, id), input = { labelIds = tern.json.array(nextIds) }, back = { labelIds = tern.json.array(prev) } })
		end
	end
	if skipped > 0 then
		state.cx:toast("error", "Edit labels in Linear for " .. skipped .. (if skipped == 1 then " issue" else " issues"), "They have more than 50 labels, more than the board loads")
	end
	pushAll(state, steps, "Update", "Updated")
end

-- Cancels every issue of `ids`, as ✕ does one, with one undo for all of them.
local function cancelMany(state: State, ids: { string })
	local cancelId = Model.cancelState(state.states)
	if not cancelId then
		state.cx:toast("error", "Cancel failed", "This team has no canceled state")
		return
	end
	local steps: { Step } = {}
	for _, id in ids do
		local issue = find(state, id)
		if issue then
			local prevId = issue.state.id
			table.insert(steps, { id = id, ov = { gone = true }, input = { stateId = cancelId }, back = { stateId = prevId }, backState = prevId })
		end
	end
	pushAll(state, steps, "Cancel", "Canceled")
end

-- Opens a Status/Priority/Assignee/Labels list for `ids`: the create modal's popover on a Draft of its
-- own, anchored under `anchor`'s `kind` child. One issue's own value is checked, as in Linear; Labels
-- checks the labels every issue of `ids` has.
local function openChoice(state: State, ids: { string }, kind: BulkKind, anchor: string, cx: BlockCx): Choice
	local d = Create.new(UNSET_STATE, UNSET_PERSON)
	d.root, d.anchor, d.priority = anchor, anchor, UNSET_PRIORITY
	local one = if #ids == 1 then find(state, ids[1]) else nil
	if one then
		d.stateId = Model.effective(one, state.overlay) or UNSET_STATE
		d.priority = if type(one.priority) == "number" then one.priority else 0
		d.assigneeId = if type(one.assignee) == "table" then one.assignee.id else nil
	end
	local shared: { string }? = nil
	for _, id in ids do
		local issue = find(state, id)
		local mine = if issue then labelIdsOf(issue) else {}
		if not shared then
			shared = mine
		else
			local both: { string } = {}
			for _, l in shared do
				if table.find(mine, l) then
					table.insert(both, l)
				end
			end
			shared = both
		end
	end
	d.labelIds = table.clone(shared or {})
	Create.openPop(d, kind, cx)
	if (kind == "assignee" or kind == "labels") and not state.meta then
		loadMeta(state)
	end
	return { d = d, ids = ids, stateId = d.stateId, priority = d.priority, assigneeId = d.assigneeId, labelIds = shared or {} }
end

-- Once the list closed, writes what was picked in it (nothing after Esc or a click outside);
-- false while it is still open.
local function takeChoice(state: State, c: Choice): boolean
	local d = c.d
	if d.pop then
		return false
	end
	if d.stateId ~= c.stateId then
		applyMany(state, c.ids, "status", d.stateId)
	elseif d.priority ~= c.priority then
		applyMany(state, c.ids, "priority", tostring(d.priority))
	elseif d.assigneeId ~= c.assigneeId then
		applyMany(state, c.ids, "assignee", d.assigneeId or "none")
	else
		-- The Labels list stays open for several toggles, so its changes apply when it closes.
		local added, removed = {}, {}
		for _, l in d.labelIds do
			if not table.find(c.labelIds, l) then
				table.insert(added, l)
			end
		end
		for _, l in c.labelIds do
			if not table.find(d.labelIds, l) then
				table.insert(removed, l)
			end
		end
		if #added > 0 or #removed > 0 then
			applyLabels(state, c.ids, added, removed)
		end
	end
	return true
end

-- Context menu ----------------------------------------------------------------

type Item = { key: string, text: string?, hint: string?, sub: boolean?, danger: boolean?, chat: Chat? }

local SEP: Item = { key = "sep" }

-- The node path the menu hangs under: its anchor, else the issue's row or card.
local function menuAnchor(state: State, m: Menu): string
	if m.anchor then
		return m.anchor
	end
	local stateId = stateIdOf(state, m.id) or ""
	if state.view == "tasks" then
		local st = Model.stateById(state.states, stateId)
		local rows = if st and st.type == "backlog" then "rows-backlog" elseif st and st.type == "completed" then "rows-done" else "rows"
		return "main.tasks.left." .. rows .. "." .. m.id
	end
	return listPath(state, stateId) .. "." .. m.id
end

-- The menu's entries, or the open chats once "Send to chat" is drilled into; several issues get
-- only what applies to all of them. The issue view's ⋯ leaves out what its sidebar and title
-- already do (Status, Priority, Assignee, Rename) and Open issue.
local function menuItems(state: State, m: Menu): { Item }
	if m.chats then
		local chats = state.chats
		if not chats then
			return { { key = "none", text = "Loading chats…" } }
		end
		local out: { Item } = {}
		for i, c in chats do
			table.insert(out, { key = "chat-" .. i, text = c.label, chat = c })
		end
		return out
	end
	if m.split then
		return { { key = "start", text = "▷ New chat" }, { key = "send", text = "Send to a session", sub = true } }
	end
	local n = #m.ids
	-- The card sits beside the board, so its ⋯ offers everything a row's does.
	local board = state.detail == nil or state.detail.card == true
	local cancelText = if n > 1 then "Cancel " .. n .. " issues" else "Cancel issue"
	local items: { Item } = if board then {
		{ key = "status", text = "Status", sub = true },
		{ key = "priority", text = "Priority", sub = true },
		{ key = "assignee", text = "Assignee", sub = true },
		SEP,
	} else {}
	if n == 1 then
		local a = state.agents[m.id]
		if a then
			table.insert(items, 1, { key = "unlink", text = "Unlink chat" })
		end
		if a and a.pane then
			table.insert(items, 1, { key = "chat", text = "Open chat" })
		elseif a and a.resume and a.key then
			table.insert(items, 1, { key = "chat", text = "Resume chat" })
		end
		if board then
			table.insert(items, { key = "open", text = "Open issue", hint = "Enter" })
		end
		table.insert(items, { key = "start", text = "▷ Start in omp" })
		table.insert(items, { key = "send", text = "Send to chat", sub = true })
		table.insert(items, { key = "web", text = "Open in Linear" })
		table.insert(items, { key = "copy-id", text = "Copy ID" })
		table.insert(items, { key = "copy-link", text = "Copy link" })
		table.insert(items, SEP)
		if board then
			table.insert(items, { key = "rename", text = "Rename", hint = "R" })
		end
	else
		table.insert(items, { key = "start", text = "▷ Start in omp" })
		table.insert(items, { key = "send", text = "Send to chat", sub = true })
		table.insert(items, { key = "copy-id", text = "Copy IDs" })
		table.insert(items, SEP)
	end
	table.insert(items, { key = "cancel", text = if m.armed then cancelText .. "?" else cancelText, hint = if board then "Del" else nil, danger = true })
	return items
end

-- Opens the menu on issue `id`: on the whole selection when `id` is ticked, else on `id` alone.
local function openMenu(state: State, id: string)
	if not find(state, id) then
		return
	end
	local ids = if state.picked[id] then pickedIds(state) else { id }
	state.menu, state.sel, state.confirm = { id = id, ids = ids, cursor = 1, armed = false }, id, nil
end

-- Opens the Start dropdown of issue `id` under its List row's split button or its card's ▷.
local function openSplit(state: State, id: string)
	if not find(state, id) then
		return
	end
	local at = listPath(state, stateIdOf(state, id) or "") .. "." .. id .. (if state.view == "list" then ".split" else ".chips.start")
	state.menu, state.sel, state.confirm = { id = id, ids = { id }, cursor = 1, armed = false, anchor = at, split = true }, id, nil
end

-- Closes the menu, taking the caret out of its list's search field.
local function closeMenu(state: State)
	local m = state.menu
	state.menu = nil
	if m and m.choice then
		Create.closePop(m.choice.d, state.cx)
	end
end

-- From the list or the chats back to the menu's entries.
local function menuBack(state: State, m: Menu, cx: BlockCx)
	if m.choice then
		Create.closePop(m.choice.d, cx)
		m.choice = nil
	elseif m.chats then
		m.chats = false
		for i, it in menuItems(state, m) do
			if it.key == "send" then
				m.cursor = i
			end
		end
	end
end

-- Runs entry `key` of the menu.
local function runItem(state: State, m: Menu, key: string, cx: BlockCx)
	local issue = find(state, m.id)
	if not issue then
		closeMenu(state)
		return
	end
	if key == "status" or key == "priority" or key == "assignee" then
		m.choice = openChoice(state, m.ids, key :: BulkKind, menuAnchor(state, m), cx)
		return
	elseif key == "send" then
		-- The open chats are window-only: the title asks the window half, which answers with "chats".
		m.chats, m.cursor, state.chats, state.listing = true, 1, nil, true
		return
	elseif key == "none" then
		return
	elseif key == "cancel" and not m.armed then
		m.armed = true
		return
	end
	closeMenu(state)
	local chat = string.match(key, "^chat%-(%d+)$")
	if chat then
		local c = state.chats and state.chats[tonumber(chat) :: number]
		if c then
			sendToChat(state, m.ids, c)
		end
		return
	end
	if key == "chat" then
		openChat(state, m.id)
	elseif key == "unlink" then
		unlinkChat(state, m.id)
	elseif key == "open" then
		openDetail(state, m.id)
	elseif key == "start" then
		startAgent(state, m.ids)
	elseif key == "web" and type(issue.url) == "string" then
		cx:open(issue.url)
	elseif key == "copy-id" then
		local idents: { string } = {}
		for _, id in m.ids do
			local it = find(state, id)
			if it then
				table.insert(idents, it.identifier)
			end
		end
		cx:copy(table.concat(idents, ", "))
		cx:toast("success", "Copied " .. table.concat(idents, ", "))
	elseif key == "copy-link" and type(issue.url) == "string" then
		cx:copy(issue.url)
		cx:toast("success", "Copied the link to " .. issue.identifier)
	elseif key == "rename" then
		beginRename(state, m.id)
	elseif key == "cancel" then
		if #m.ids == 1 then
			cancel(state, m.id)
		else
			cancelMany(state, m.ids)
			unpick(state)
		end
	end
end

-- A key while the menu is open; it takes every key, so nothing acts on the board behind it.
local function menuKey(state: State, m: Menu, k: Key, cx: BlockCx): boolean
	local name = k.name
	local c = m.choice
	if c then
		local pop = c.d.pop
		if name == "left" or (name == "backspace" and pop and pop.q.text == "") then
			menuBack(state, m, cx)
			return true
		end
		Create.popKey(c.d, k, ctxOf(state), cx)
		if takeChoice(state, c) then
			closeMenu(state)
		end
		return true
	end
	local items = menuItems(state, m)
	if name == "escape" then
		closeMenu(state)
	elseif m.chats and (name == "left" or name == "backspace") then
		menuBack(state, m, cx)
	elseif name == "up" or name == "k" or name == "down" or name == "j" then
		local dir = if name == "up" or name == "k" then -1 else 1
		local i = m.cursor + dir
		while items[i] and items[i].key == "sep" do
			i += dir
		end
		if items[i] then
			m.cursor = i
		end
	elseif name == "enter" or name == "right" then
		local it = items[m.cursor]
		if it and (name == "enter" or it.sub) then
			runItem(state, m, it.key, cx)
		end
	end
	return true
end

-- Actions -------------------------------------------------------------------

-- Keys skip collapsed columns and groups, as if they were empty.
local function keyColumns(state: State): ({ Column }, number?)
	local cols: { Column } = {}
	for _, col in columnsOf(state) do
		table.insert(cols, if state.folded[col.state.id] then { state = col.state, issues = {} } else col)
	end
	return cols, if visible(cols, state.sel) then Model.columnIndex(cols, stateIdOf(state, state.sel)) else nil
end

local function act(state: State, name: string, value: string, cx: BlockCx)
	local d = state.draft
	if d and string.sub(name, 1, 3) == "cm-" then
		local r = Create.act(d, name, value, ctxOf(state), cx)
		if r == "submit" then
			submitDraft(state)
		elseif r == "close" then
			closeDraft(state, true)
		elseif r == "rewrite" then
			rewriteDraft(state, d)
		end
		return
	end
	local cl = state.cleanup
	if cl and string.sub(name, 1, 3) == "wt-" then
		if Cleanup.act(cl, name, cleanupHost(state)) == "close" then
			closeCleanup(state)
		end
		return
	elseif name == "cleanup" then
		if state.detail then
			closeDetail(state)
		end
		closeMenu(state)
		state.switcher = false
		state.cleanup = Cleanup.open(projectFolders(state), cleanupHost(state))
		return
	elseif name == "auto-toggle" then
		local settings = Model.autoSettings(kvGet("linear-todo.auto"))
		kvSet("linear-todo.auto", { on = not settings.on, max = settings.max })
		state.cx:toast("info", if settings.on then "Auto-start off" else "Auto-start on")
		state.cx:render()
		autoTick(state)
		return
	end
	-- The bulk bar's and the menu's lists come before the issue view: the card shows beside them.
	local b = state.bulk
	if b and string.sub(name, 1, 3) == "cm-" then
		Create.act(b.d, name, value, ctxOf(state), cx)
		if takeChoice(state, b) then
			state.bulk = nil
		end
		return
	end
	local m = state.menu
	if m then
		local c = m.choice
		if c and string.sub(name, 1, 3) == "cm-" then
			Create.act(c.d, name, value, ctxOf(state), cx)
			if takeChoice(state, c) then
				closeMenu(state)
			end
			return
		elseif name == "menu-run" then
			runItem(state, m, value, cx)
			return
		elseif name == "menu-back" then
			menuBack(state, m, cx)
			return
		elseif name == "menu-close" then
			closeMenu(state)
			return
		end
	end
	local dt = state.detail
	if dt and (string.sub(name, 1, 3) == "cm-" or string.sub(name, 1, 3) == "dt-") then
		local before, left = Detail.snapshot(dt.d), dt.d.focus
		local r = Detail.act(dt, name, value, ctxOf(state), cx)
		-- A click that takes the caret out of the title or description (or closes the view)
		-- saves that field first; `refresh` would otherwise put Linear's value back.
		if left and (dt.d.focus ~= left or r == "close") then
			runDetail(state, dt, left)
		end
		if type(r) == "string" then
			runDetail(state, dt, r)
		end
		saveProps(state, dt, before)
		return
	end
	if name ~= "ws-pop" then
		state.switcher = false
	end
	if name == "ws-pop" then
		state.switcher = not state.switcher
		return
	elseif name == "ws-add" then
		-- Storing a key needs the keychain, which only the window half reaches. Blocks can't call
		-- it, so the title says Model.ADD_TITLE and the window answers with its key prompt.
		state.adding = true
		return
	elseif name == "ws-added" then
		state.adding = false
		return
	elseif name == "started" then
		state.starting = false
		return
	elseif name == "sent" then
		state.sending = false
		return
	elseif name == "start" then
		startAgent(state, { value })
		return
	elseif name == "ws" then
		switchTo(state, value)
		return
	end
	if state.lift and name ~= "sel" and name ~= "lift" and name ~= "drop" and name ~= "tgroup" then
		state.lift, state.dropState = nil, nil
	end
	if name == "sel" then
		if state.lift then
			local to, from = stateIdOf(state, value), stateIdOf(state, state.lift)
			if to and to ~= from then
				move(state, state.lift, to)
			end
			state.lift, state.dropState = nil, nil
			return
		end
		state.confirm = nil
		if state.view ~= "tasks" then
			openDetail(state, value)
		elseif state.detail and state.detail.id == value then
			state.sel = value
		else
			openDetail(state, value, true)
		end
	elseif name == "open" then
		openDetail(state, value)
	elseif name == "tglyph" then
		-- A linked issue's glyph shows its chat's state, and clicking it goes there.
		local c = chatOf(state, value)
		if c and c.open then
			openChat(state, value)
		else
			toggleDone(state, value)
		end
	elseif name == "chat" then
		openChat(state, value)
	elseif name == "chats-board" then
		-- Only the window half opens canvases: it takes this with the focus request.
		kvSet("linear-todo.focus", { chats = true })
		state.focusing = true
	elseif name == "tdone" then
		toggleDone(state, value)
	elseif name == "tback" then
		toggleBacklog(state, value)
	elseif name == "tgroup" then
		local g = state.groupsOpen
		if value == "backlog" then
			g.backlog = not g.backlog
		elseif value == "done" then
			g.done = not g.done
		end
	elseif name == "menu" then
		openMenu(state, value)
	elseif name == "split" then
		openSplit(state, value)
	elseif name == "lift" then
		if state.lift == value then
			state.lift, state.dropState = nil, nil
		else
			state.lift, state.sel, state.confirm = value, value, nil
			state.dropState = stateIdOf(state, value)
		end
	elseif name == "drop" then
		local lifted = state.lift
		if lifted then
			move(state, lifted, value)
		end
		state.lift, state.dropState = nil, nil
	elseif name == "add" then
		openDraft(state, value, false)
	elseif name == "new" then
		-- The header button: same State as `c`.
		local col = defaultColumn(keyColumns(state))
		if col then
			openDraft(state, col.state.id, false)
		end
	elseif name == "rename" then
		beginRename(state, value)
	elseif name == "cancel" then
		state.sel = value
		if state.confirm == value then
			state.confirm = nil
			cancel(state, value)
		else
			state.confirm = value
		end
	elseif name == "pick" or name == "pick-range" then
		pick(state, value, name == "pick-range")
	elseif name == "unpick" then
		unpick(state)
	elseif name == "bulk-pop" then
		if state.confirm == BULK then
			state.confirm = nil
		end
		if value == "status" or value == "priority" or value == "assignee" or value == "labels" then
			state.bulk = openChoice(state, pickedIds(state), value :: BulkKind, BULK_BAR, cx)
		end
	elseif name == "bulk-cancel" then
		if state.confirm == BULK then
			state.confirm = nil
			cancelMany(state, pickedIds(state))
			unpick(state)
		else
			state.confirm = BULK
		end
	elseif name == "bulk-start" then
		if state.confirm == BULK then
			state.confirm = nil
		end
		startAgent(state, pickedIds(state))
	elseif name == "undo" then
		local u = fresh(state)
		if u then
			state.undo = nil
			u.revert()
		end
	elseif name == "sync" then
		fetch(state, true)
	elseif name == "view" then
		if value == "kanban" or value == "list" or value == "tasks" then
			-- The field's node path depends on the View; the card belongs to the Tasks View.
			state.view, state.edit, state.addFocus = value, nil, false
			if value ~= "tasks" and state.detail and state.detail.card then
				state.detail = nil
			end
			kvSet("linear-todo.view", value)
		end
	elseif name == "fold" then
		if state.folded[value] then
			state.folded[value] = nil
		else
			state.folded[value] = true
		end
		kvSet("linear-todo.folded", state.folded)
		return
	elseif name == "mine" or name == "chat-filter" then
		if name == "mine" then
			state.mine = not state.mine
			kvSet("linear-todo.mine", state.mine)
		elseif table.find(Model.CHAT_KINDS, value) then
			state.chatFilter = if state.chatFilter == value then nil else value
		end
		local cols = columnsOf(state)
		if not visible(cols, state.sel) then
			state.sel, state.confirm = nil, nil
		end
		for id in state.picked do
			if not visible(cols, id) then
				state.picked[id] = nil
			end
		end
	elseif name == "size" then
		local w, h = state.cardW, state.cardH
		if value == "w+" or value == "w-" then
			w = math.clamp((w or 32) + (if value == "w+" then 4 else -4), 20, 80)
		elseif value == "h+" or value == "h-" then
			h = math.clamp(h + (if value == "h+" then 1 else -1), 1, 12)
		elseif value == "reset" then
			w, h = nil, 2
		end
		state.cardW, state.cardH = w, h
		kvSet("linear-todo.size", { w = w, h = h })
	end
end

-- The first column from index `from` stepping `dir` that has an issue, else nil.
local function nextFilled(cols: { Column }, from: number, dir: number): Column?
	local i = from + dir
	while i >= 1 and i <= #cols do
		if #cols[i].issues > 0 then
			return cols[i]
		end
		i += dir
	end
	return nil
end

-- The id of a column's top issue as shown: List rows are nested, Kanban cards are not.
local function firstShown(state: State, col: Column): string
	return (if state.view == "list" then (Model.nest(col.issues))[1] else col.issues[1]).id
end

-- Enter in the Tasks View's add field: an issue titled with its text in the first unstarted State,
-- created as the New issue modal creates one; once Linear has it, it is selected and its card opened.
local function addIssue(state: State)
	local title = string.match(state.add.text, "^%s*(.-)%s*$") or ""
	if title == "" then
		return
	end
	local s = setupOf()
	if not s or not state.key or s.teamId ~= state.teamId then
		state.cx:toast("error", "No Linear workspace yet", "Run Linear: add workspace")
		return
	end
	local stateId = firstState(state, "unstarted")
	if not stateId then
		state.cx:toast("error", "Create failed", "This team has no unstarted state")
		return
	end
	local d = Create.new(stateId, if state.mine then s.viewerId else nil)
	Field.reset(d.title, title)
	Field.reset(state.add, "")
	-- The reset made a new node: put the caret back for the next issue.
	state.cx:frame({ { "focus", ADD_FIELD .. "_" .. state.add.rev } })
	submitDraft(state, d, function(issue: any)
		local dt = state.detail
		if state.view == "tasks" and not state.draft and not (dt and not dt.card) then
			openDetail(state, issue.id, true)
		end
	end)
end

local function onKey(state: State, k: Key, cx: BlockCx): boolean?
	local d = state.draft
	if d then
		local r = Create.key(d, k, ctxOf(state), cx)
		if r == "submit" then
			submitDraft(state)
			return true
		elseif r == "close" then
			closeDraft(state, true)
			return true
		end
		return r :: boolean
	end
	local cl = state.cleanup
	if cl then
		local r = Cleanup.key(cl, k, cleanupHost(state))
		if r == "close" then
			closeCleanup(state)
		end
		-- While the clean-up is open no key reaches the board behind it.
		return r ~= false
	end
	-- The issue view's "Send to chat" list sits over it.
	local m = state.menu
	if m then
		return menuKey(state, m, k, cx)
	end
	if state.searchFocus then
		-- Enter keeps the search and returns to the board; Esc clears it.
		local what = Field.edit_key(state.search, k, cx)
		if what == "blur" then
			Field.reset(state.search, "")
		end
		if what == "submit" or what == "blur" then
			state.searchFocus = false
			cx:frame({ { "focus", tern.json.null } })
		elseif what == nil then
			return false
		end
		return true
	end
	if state.addFocus then
		local what = Field.edit_key(state.add, k, cx)
		if what == "submit" then
			addIssue(state)
		elseif what == "blur" then
			Field.reset(state.add, "")
			state.addFocus = false
			cx:frame({ { "focus", tern.json.null } })
		elseif what == nil then
			return false
		end
		return true
	end
	local b = state.bulk
	if b then
		local used = Create.popKey(b.d, k, ctxOf(state), cx)
		if takeChoice(state, b) then
			state.bulk = nil
		end
		return used
	end
	-- The card takes keys only while a field or list of its own is open; else they act on the board.
	local dt = state.detail
	if dt and (not dt.card or dt.d.pop or dt.d.focus or dt.commenting) then
		local before = Detail.snapshot(dt.d)
		local r = Detail.key(dt, k, ctxOf(state), cx)
		if type(r) == "string" then
			runDetail(state, dt, r)
		end
		saveProps(state, dt, before)
		return r ~= false
	end
	if state.switcher then
		local n = tonumber(k.name)
		if k.name == "escape" then
			state.switcher = false
			return true
		elseif n and n >= 1 and n <= 9 and not (k.ctrl or k.meta or k.alt) then
			local w = workspaces()[n]
			state.switcher = false
			if w then
				switchTo(state, w.orgId)
			end
			return true
		end
		-- The open menu takes every other key too, so nothing acts on the board behind it.
		return true
	end
	local e = state.edit
	if e then
		local what = Field.edit_key(e.field, k, cx)
		if what == "submit" then
			commitEdit(state)
		elseif what == "blur" then
			endEdit(state, true)
		elseif what == nil then
			return false
		end
		return true
	end
	local name = k.name
	local mod = k.ctrl or k.meta
	if mod and not k.alt and name == "z" then
		if not fresh(state) then
			return false
		end
		act(state, "undo", "", cx)
		return true
	end
	local cols, selIdx = keyColumns(state)
	if k.alt and not mod and name == "c" then
		-- Linear's "create from template".
		local col = defaultColumn(cols, selIdx)
		if not col then
			return false
		end
		openDraft(state, col.state.id, true)
		return true
	end
	if mod or k.alt then
		return false
	end
	if name == "/" or name == "slash" then
		state.searchFocus = true
		cx:frame({ { "focus", SEARCH_FIELD .. "_" .. state.search.rev } })
		return true
	end
	if state.view == "tasks" then
		if name == "left" or name == "h" or name == "right" or name == "l" then
			return false
		elseif name == "up" or name == "k" or name == "down" or name == "j" then
			local order = taskOrder(state)
			local at: number? = nil
			for i, issue in order do
				if issue.id == state.sel then
					at = i
				end
			end
			local to = if at then order[at + (if name == "up" or name == "k" then -1 else 1)] else order[1]
			if not to then
				return false
			end
			state.sel, state.confirm = to.id, nil
			if state.lift then
				-- A lifted issue drops into the State of the row the selection is on.
				state.dropState = stateIdOf(state, to.id)
			elseif state.detail then
				openDetail(state, to.id, true)
			end
			return true
		elseif name == "a" then
			state.addFocus = true
			cx:frame({ { "focus", ADD_FIELD .. "_" .. state.add.rev } })
			return true
		end
	end
	local horizontal = if name == "left" or name == "h" then -1 elseif name == "right" or name == "l" then 1 else 0
	if horizontal ~= 0 then
		if k.shift and (name == "left" or name == "right") then
			local to = if selIdx then cols[selIdx + horizontal] else nil
			if not to or not state.sel then
				return false
			end
			move(state, state.sel, to.state.id)
			return true
		end
		if state.lift then
			local at = Model.columnIndex(cols, state.dropState)
			local to = if at then cols[at + horizontal] else nil
			if not to then
				return false
			end
			state.dropState = to.state.id
			return true
		end
		local to = nextFilled(cols, selIdx or (if horizontal > 0 then 0 else #cols + 1), horizontal)
		if not to then
			return false
		end
		state.sel, state.confirm = firstShown(state, to), nil
		return true
	end
	if name == "up" or name == "k" or name == "down" or name == "j" then
		local dir = if name == "up" or name == "k" then -1 else 1
		if not selIdx then
			local to = nextFilled(cols, 0, 1)
			if not to then
				return false
			end
			state.sel, state.confirm = firstShown(state, to), nil
			return true
		end
		-- Kanban steps within the column; List runs on across the State groups.
		local seq: { any } = if state.view == "list" then Model.list(cols) else cols[selIdx].issues
		for i, issue in seq do
			if issue.id == state.sel then
				local nxt = seq[i + dir]
				if not nxt then
					return false
				end
				state.sel, state.confirm = nxt.id, nil
				return true
			end
		end
		return false
	end
	if name == "enter" then
		if state.lift then
			act(state, "drop", state.dropState or "", cx)
		elseif state.sel then
			openDetail(state, state.sel)
		else
			return false
		end
		return true
	elseif name == "space" then
		if state.lift then
			act(state, "drop", state.dropState or "", cx)
		elseif state.sel then
			act(state, "lift", state.sel, cx)
		else
			return false
		end
		return true
	elseif name == "escape" then
		if next(state.picked) ~= nil then
			unpick(state)
		elseif state.lift then
			state.lift, state.dropState = nil, nil
		elseif state.confirm then
			state.confirm = nil
		elseif state.detail then
			-- Only the Tasks View's card gets here (the issue view takes its own keys).
			closeDetail(state)
		elseif state.sel then
			state.sel = nil
		else
			return false
		end
		return true
	elseif name == "m" and state.sel and find(state, state.sel) then
		openMenu(state, state.sel)
		return true
	elseif (name == "r" or name == "f2") and state.sel then
		act(state, "rename", state.sel, cx)
		return true
	elseif name == "x" and state.sel then
		act(state, "pick", state.sel, cx)
		return true
	elseif name == "c" then
		local col = defaultColumn(cols, selIdx)
		if not col then
			return false
		end
		act(state, "add", col.state.id, cx)
		return true
	elseif (name == "delete" or name == "backspace") and state.sel then
		act(state, "cancel", state.sel, cx)
		return true
	end
	return false
end

-- View ----------------------------------------------------------------------

local function el(tag: string, role: string, key: string, props: { [string]: any }?, children: { Node }?): Node
	local p: { [string]: any } = props or {}
	p.role = ROLE .. role
	p.key = key
	return ui.el(tag, p, children)
end

local function region(role: string, kids: { Node }): Node
	local n: any = ui.col(kids)
	n.p = n.p or {}
	n.p.role = ROLE .. role
	return n
end

local function flag(on: boolean): string?
	return if on then "true" else nil
end

-- A workspace's initials on a colour of its own, as Linear's workspace menu draws it.
local function wsAvatar(w: any, key: string): Node
	local sum = 0
	for i = 1, #w.orgId do
		sum += string.byte(w.orgId, i)
	end
	local colours = { "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink" }
	return el("span", "ws-avatar", key, { class = "lt-ws-avatar", attrs = { ["data-c"] = colours[sum % #colours + 1] }, text = Model.initials(w.orgName) })
end

-- Grip, rename, start, cancel and ⋮ (the issue menu): the per-issue controls of a card or row.
-- Cards pass withStart=false: their ▷ sits at the card's bottom-right instead.
local function controls(state: State, id: string, into: { Node }, withStart: boolean)
	local armed = state.confirm == id
	table.insert(into, el("button", "grip", "grip", {
		class = "lt-grip",
		text = "⠿",
		aria = "Move",
		title = if state.lift == id then "Cancel move" else "Pick up, then click a column",
		actions = { click = "lift=" .. id },
	}))
	table.insert(into, el("button", "act", "rename", { class = "lt-act", text = "✎", aria = "Rename", title = "Rename", actions = { click = "rename=" .. id } }))
	if withStart then
		-- A split button: ▷ Start starts at once, ▾ opens the dropdown (New chat / Send to a session).
		local m = state.menu
		table.insert(into, el("div", "split", "split", { class = "lt-split" }, {
			el("button", "start", "start", { class = "lt-start lt-split-main", text = "▷ Start", aria = "Start in omp", title = "Start in omp", actions = { click = "start=" .. id } }),
			el("button", "split-caret", "caret", {
				class = "lt-start lt-split-caret",
				text = "▾",
				aria = "Start or send to a session",
				title = "Start in a new chat or send to a session",
				attrs = { ["data-open"] = flag(m ~= nil and m.split == true and m.id == id) },
				actions = { click = "split=" .. id },
			}),
		}))
	end
	table.insert(into, el("button", "act", "cancel", {
		class = "lt-act lt-del",
		text = if armed then "Cancel?" else "✕",
		aria = "Cancel issue",
		title = if armed then "Click again to cancel the issue" else "Cancel issue",
		attrs = { ["data-confirm"] = flag(armed) },
		actions = { click = "cancel=" .. id },
	}))
	local m = state.menu
	table.insert(into, el("button", "act", "more", {
		class = "lt-act",
		text = "⋮",
		aria = "More actions",
		title = "More actions (m)",
		attrs = { ["data-open"] = flag(m ~= nil and m.id == id and m.anchor == nil) },
		actions = { click = "menu=" .. id },
	}))
end

local function avatar(issue: any): Node?
	local a = issue.assignee
	if type(a) ~= "table" then
		return nil
	end
	-- The full name gives Linear's two-letter initials; displayName is a one-word handle.
	return el("span", "avatar", "avatar", { class = "lt-avatar", text = Model.initials(a.name or a.displayName), title = a.name })
end

local function prio(issue: any): Node
	local pc = Model.prioClass(issue.priority)
	local bars: { Node }? = nil
	if pc ~= "p1" then
		bars = {
			el("span", "bar", "b1", { class = "lt-bar" }),
			el("span", "bar", "b2", { class = "lt-bar" }),
			el("span", "bar", "b3", { class = "lt-bar" }),
		}
	end
	return el("span", "prio", "prio", {
		class = "lt-prio",
		attrs = { ["data-p"] = pc },
		text = if pc == "p1" then "!" else nil,
		title = PRIO_NAME[tonumber(string.sub(pc, 2)) or 0],
	}, bars)
end

-- Labels, then the estimate.
local function extras(issue: any, into: { Node })
	local labels = issue.labels and issue.labels.nodes
	if type(labels) == "table" then
		for i, l in labels do
			table.insert(into, el("span", "label", "l" .. i, { class = "lt-label", attrs = { ["data-c"] = Model.labelClass(l.color) } }, {
				el("span", "dot", "dot", { class = "lt-dot" }),
				el("span", "label-name", "name", { class = "lt-label-name", text = l.name }),
			}))
		end
	end
	local est = Model.estimate(issue.estimate)
	if est then
		table.insert(into, el("span", "est", "est", { class = "lt-est", text = est, title = "Estimate" }))
	end
end

-- Sub-issue progress "done/total" behind a ring; nil when the issue has no sub-issues.
local function progress(issue: any): Node?
	local done, total = Model.progress(issue)
	if total == 0 then
		return nil
	end
	return el("span", "progress", "progress", {
		class = "lt-progress",
		title = done .. " of " .. total .. " sub-issues done",
		attrs = { ["data-p"] = if done == total then "done" elseif done > 0 then "part" else nil },
	}, {
		el("span", "ring", "ring", { class = "lt-ring" }),
		el("span", "progress-n", "n", { class = "lt-progress-n", text = done .. "/" .. total }),
	})
end

local function titleNode(state: State, issue: any, stateId: string, title: string, max: any): Node
	local e = state.edit
	if e and e.issueId == issue.id then
		return Field.node("input", { key = "title", role = ROLE .. "input" }, e.field, title, listPath(state, stateId) .. "." .. issue.id .. ".title")
	end
	return el("div", "title", "title", { class = "lt-title", text = title, max = max })
end

-- A sub-issue row's indent: a 24px cell per level carrying the connector lines; the last cell
-- holds the elbow into this row.
local function treeNode(t: Model.Tree): Node
	local cells: { Node } = {}
	for k = 1, t.depth - 1 do
		table.insert(cells, el("span", "rail", "r" .. k, { class = "lt-rail", attrs = { ["data-on"] = flag(t.rails[k] == true) } }))
	end
	table.insert(cells, el("span", "elbow", "elbow", { class = "lt-elbow", attrs = { ["data-last"] = flag(t.last) } }, {
		el("span", "elbow-top", "top", { class = "lt-elbow-top" }),
		el("span", "elbow-stem", "stem", { class = "lt-elbow-stem" }),
	}))
	return el("span", "tree", "tree", { class = "lt-tree" }, cells)
end

-- The tick box at an issue's left edge: shown on hover, and on every issue while any is ticked.
local function pickBox(state: State, id: string): Node
	return el("input", "pick", "pick", {
		type = "checkbox",
		name = "pick",
		value = id,
		checked = state.picked[id] == true,
		class = "lt-pick",
		aria = "Select issue",
		title = "Select (x) · Shift-click selects a range",
		attrs = { ["data-show"] = flag(next(state.picked) ~= nil) },
	})
end

-- Props shared by a card and a row: selection, pending and drop marks, and the click that opens it.
local function itemProps(state: State, issue: any, class: string, dropHere: boolean): { [string]: any }
	local id = issue.id
	return {
		class = class,
		attrs = {
			["data-sel"] = flag(state.sel == id),
			["data-confirm"] = flag(state.confirm == id),
			["data-pending"] = flag(state.overlay[id] ~= nil),
			["data-drop"] = flag(dropHere),
			["data-picked"] = flag(state.picked[id] == true),
		},
		mark = if state.lift == id then "pick" else nil,
		actions = { click = "sel=" .. id },
	}
end

-- Issue `id`'s chat badge (`c` from chatOf): a button that opens the chat, or a plain span when it
-- cannot be opened (closed for good, or only blocked by the CI watch).
local function chatBadge(id: string, c: ChatView, class: string): Node
	return el(if c.open then "button" else "span", "chat", "chat", {
		class = class,
		text = c.text,
		title = c.tip,
		attrs = { ["data-kind"] = c.kind },
		actions = if c.open then { click = "chat=" .. id } else nil,
	})
end

local function card(state: State, issue: any, col: Column, liftState: string?): Node
	local id = issue.id
	local _, title = Model.effective(issue, state.overlay)
	local top: { Node } = {
		pickBox(state, id),
		el("span", "id", "id", { class = "lt-id", text = issue.identifier }),
	}
	local parent = issue.parent
	if type(parent) == "table" and type(parent.identifier) == "string" then
		table.insert(top, el("span", "parent", "parent", { class = "lt-parent", text = "↳ " .. parent.identifier, title = "Sub-issue of " .. parent.identifier }))
	end
	local chat = chatOf(state, id)
	if chat then
		table.insert(top, chatBadge(id, chat, "lt-chat"))
	end
	table.insert(top, el("span", "spacer", "sp", { class = "lt-spacer" }))
	controls(state, id, top, false)
	local av = avatar(issue)
	if av then
		table.insert(top, av)
	end
	local chips: { Node } = {
		prio(issue),
		el("span", "state", "state", { class = "lt-state", attrs = { ["data-type"] = col.state.type }, title = col.state.name }),
	}
	extras(issue, chips)
	local pg = progress(issue)
	if pg then
		table.insert(chips, pg)
	end
	table.insert(chips, el("span", "spacer", "sp", { class = "lt-spacer" }))
	local m = state.menu
	table.insert(chips, el("button", "start", "start", {
		class = "lt-start lt-start-icon",
		text = "▷",
		aria = "Start or send to a session",
		title = "Start in a new omp chat or send to a session",
		attrs = { ["data-open"] = flag(m ~= nil and m.split == true and m.id == id) },
		actions = { click = "split=" .. id },
	}))
	local props = itemProps(state, issue, "lt-card", liftState ~= nil and col.state.id ~= liftState)
	props.attrs["data-chat"] = chat and chat.kind
	-- Top row and chips take about three lines; the title gets the rest.
	props.min = { h = (state.cardH + 3) .. "lines" }
	return el("div", "card", id, props, {
		el("div", "top", "top", { class = "lt-top" }, top),
		titleNode(state, issue, col.state.id, title, { h = state.cardH .. "lines" }),
		el("div", "chips", "chips", { class = "lt-chips" }, chips),
	})
end

-- `kids`: its sub-issues follow it in this group (the connector line starts under it). `cell`: some
-- Issue has a chat, so every row gets the chat cell and the badges line up as a column.
local function row(state: State, issue: any, col: Column, liftState: string?, tree: Model.Tree, kids: boolean, cell: boolean): Node
	local id = issue.id
	local _, title = Model.effective(issue, state.overlay)
	local items: { Node } = { pickBox(state, id) }
	if tree.depth > 0 then
		table.insert(items, treeNode(tree))
	end
	table.insert(items, prio(issue))
	table.insert(items, el("span", "id", "id", { class = "lt-id", text = issue.identifier }))
	local titled = titleNode(state, issue, col.state.id, title, nil)
	table.insert(items, titled)
	local pg = progress(issue)
	if pg then
		table.insert(items, pg)
	end
	-- The title hugs its text so the pill sits right after it; an open title input fills the row instead.
	if not (state.edit and state.edit.issueId == id) then
		table.insert(items, el("span", "spacer", "sp", { class = "lt-spacer" }))
	end
	local chat = chatOf(state, id)
	if cell then
		table.insert(items, el("span", "chatcell", "chatcell", { class = "lt-chatcell" }, if chat then { chatBadge(id, chat, "lt-chat") } else nil))
	end
	extras(issue, items)
	local av = avatar(issue)
	if av then
		table.insert(items, av)
	end
	controls(state, id, items, true)
	if kids then
		table.insert(items, el("span", "stub", "stub", { class = "lt-stub" }))
	end
	local props = itemProps(state, issue, "lt-row", liftState ~= nil and col.state.id ~= liftState)
	props.attrs["data-depth"] = if tree.depth > 0 then tostring(tree.depth) else nil
	props.attrs["data-chat"] = chat and chat.kind
	return el("div", "row", id, props, items)
end

-- A Kanban column, or a List group when `list` (`cell`: its rows carry the chat cell): the same
-- head, with cards or rows under it.
local function column(state: State, col: Column, liftState: string?, list: boolean, cell: boolean): Node
	local stateId = col.state.id
	local items: { Node } = {}
	local itemClass = if list then "lt-row" else "lt-card"
	for tmp, c in state.creating do
		if c.stateId == stateId then
			table.insert(items, el("div", "card", tmp, { class = itemClass, attrs = { ["data-pending"] = "true" } }, {
				el("div", "title", "title", { class = "lt-title", text = c.title, max = { h = "2lines" } }),
				el("div", "creating", "creating", { class = "lt-creating", text = "Creating…" }),
			}))
		end
	end
	local folded = state.folded[stateId] == true
	local shown: { any } = if folded then {} else col.issues
	if list then
		local tree: { [string]: Model.Tree }
		shown, tree = Model.nest(shown)
		for i, issue in shown do
			local nxt = shown[i + 1]
			table.insert(items, row(state, issue, col, liftState, tree[issue.id], nxt ~= nil and tree[nxt.id].depth > tree[issue.id].depth, cell))
		end
	else
		for _, issue in shown do
			table.insert(items, card(state, issue, col, liftState))
		end
	end
	if #items == 0 and not list and not folded then
		table.insert(items, el("div", "none", "empty", { class = "lt-none", text = "No issues" }))
	end
	local lifted = liftState ~= nil
	local w = if list or not state.cardW then nil else { w = state.cardW .. "ch" }
	return el("div", if list then "group" else "col", stateId, {
		class = if list then "lt-group" else "lt-col",
		attrs = {
			["data-folded"] = flag(folded),
			["data-drop"] = flag(lifted and stateId ~= liftState),
			["data-target"] = flag(lifted and stateId == state.dropState),
		},
		min = w,
		max = w,
		actions = if lifted then { click = "drop=" .. stateId } else nil,
	}, {
		el("div", "col-head", "head", { class = "lt-col-head" }, {
			el("button", "fold", "fold", {
				class = "lt-fold",
				text = if folded then "▸" else "▾",
				aria = if folded then "Expand " .. col.state.name else "Collapse " .. col.state.name,
				title = if folded then "Expand" else "Collapse",
				attrs = { ["aria-expanded"] = if folded then "false" else "true" },
				actions = { click = "fold=" .. stateId },
			}),
			el("span", "state", "icon", { class = "lt-state", attrs = { ["data-type"] = col.state.type } }),
			el("span", "col-title", "label", { class = "lt-col-title", text = col.state.name }),
			el("span", "col-count", "count", { class = "lt-col-count", text = tostring(#col.issues) }),
			el("span", "spacer", "sp", { class = "lt-spacer" }),
			el("button", "add", "add", { class = "lt-add", text = "+", aria = "New issue", title = "New issue in " .. col.state.name, actions = { click = "add=" .. stateId } }),
		}),
		el("div", "list", "list", { class = if list then "lt-rows" else "lt-list" }, items),
	})
end

-- One row of the Tasks View: the State glyph (its chat's state while linked), title, a meta line
-- with pills, and the short age that hover swaps for the actions.
local function taskRow(state: State, issue: any, liftState: string?): Node
	local id = issue.id
	local stateId, title = Model.effective(issue, state.overlay)
	local st = Model.stateById(state.states, stateId)
	local stype: string = if st then st.type else "unstarted"
	local now = nowSec()
	local a = state.agents[id]
	local chat = chatOf(state, id)
	local kind = chat and chat.kind
	local meta: { Node } = {
		if chat then chatBadge(id, chat, "lt-chat lt-t-agent")
			else el("span", "t-state", "state", { class = "lt-t-state", text = if st then st.name else "" }),
	}
	local function pill(key: string, tone: string, text: string, c: string?)
		-- Not `data-tone`: Tern drops that attribute (it belongs to the `tone` prop).
		table.insert(meta, el("span", "t-pill", key, { class = "lt-t-pill", text = text, attrs = { ["data-pill"] = tone, ["data-c"] = c } }))
	end
	local pc = Model.prioClass(issue.priority)
	if pc ~= "p0" then
		pill("prio", pc, PRIO_NAME[issue.priority])
	end
	local labels = issue.labels and issue.labels.nodes
	if type(labels) == "table" then
		for i = 1, math.min(#labels, 2) do
			pill("l" .. i, "label", labels[i].name, Model.labelClass(labels[i].color))
		end
	end
	if a and a.pane then
		pill("pane", "pane", "pane")
	end
	pill("id", "id", issue.identifier)
	local done, armed = stype == "completed", state.confirm == id
	local slot: { Node } = {}
	if kind ~= "running" then
		local t = Model.epoch(issue.updatedAt)
		local ok, full = pcall(os.date, "%a %d %b %Y, %H:%M", t)
		table.insert(slot, el("span", "t-age", "age", {
			class = "lt-t-age",
			text = Model.short(issue.updatedAt, now),
			title = if t and ok and type(full) == "string" then "Updated " .. full else nil,
		}))
	end
	local function button(key: string, what: string, text: string, hint: string, click: string, confirm: boolean?): Node
		return el("button", "t-act", key, { class = "lt-t-act", text = text, aria = hint, title = hint, attrs = { ["data-kind"] = what, ["data-confirm"] = flag(confirm == true) }, actions = { click = click } })
	end
	table.insert(slot, el("div", "t-actions", "actions", { class = "lt-t-actions" }, {
		button("done", if done then "undone" else "done", if done then "↺" else "✓", if done then "Reopen" else "Mark as done", "tdone=" .. id),
		if stype == "backlog" then button("back", "unbacklog", "↑", "Move out of the Backlog", "tback=" .. id)
			else button("back", "backlog", "↓", "Move to the Backlog", "tback=" .. id),
		button("cancel", "cancel", if armed then "Cancel?" else "✕", if armed then "Click again to cancel the issue" else "Cancel issue", "cancel=" .. id, armed),
		button("grip", "grip", "⠿", if state.lift == id then "Cancel move" else "Pick up, then click an issue in the target State", "lift=" .. id),
		button("more", "more", "⋯", "More actions (m)", "menu=" .. id),
	}))
	return el("div", "t-row", id, {
		class = "lt-t-row",
		attrs = {
			["data-sel"] = flag(state.sel == id),
			["data-picked"] = flag(state.picked[id] == true),
			["data-done"] = flag(done),
			["data-mark"] = if state.lift == id then "pick" else nil,
			["data-drop"] = if liftState and stateId ~= liftState then "on" else nil,
			["data-confirm"] = flag(armed),
		},
		actions = { click = "sel=" .. id, dblclick = "open=" .. id },
	}, {
		el("button", "t-glyph", "glyph", {
			class = "lt-t-glyph",
			attrs = { ["data-kind"] = kind or stype },
			aria = if chat and chat.open then "Open its chat" elseif done then "Reopen" else "Mark as done",
			title = if chat and chat.open then "Open its chat" elseif done then "Reopen" else "Mark as done",
			actions = { click = "tglyph=" .. id },
		}),
		el("div", "t-text", "text", { class = "lt-t-text" }, {
			el("div", "t-name", "name", { class = "lt-t-name", text = title }),
			el("div", "t-meta", "meta", { class = "lt-t-meta" }, meta),
		}),
		el("div", "t-slot", "slot", { class = "lt-t-slot" }, slot),
	})
end

-- The Tasks View: "Issues" with the add field, the open issues, the folded Backlog and Done
-- groups, and the card of the opened issue beside them.
local function tasksView(state: State, cols: { Column }, liftState: string?): Node
	local g = Model.taskGroups(cols)
	local lifting = if state.lift then "on" else nil
	local function rows(key: string, issues: { any }, lead: { Node }): Node
		for _, issue in issues do
			table.insert(lead, taskRow(state, issue, liftState))
		end
		return el("div", "t-rows", key, { class = "lt-t-rows", attrs = { ["data-lift"] = lifting } }, lead)
	end
	-- Issues on their way to Linear, as the other Views show them.
	local pending: { Node } = {}
	for tmp, c in state.creating do
		local st = Model.stateById(state.states, c.stateId)
		if st and (st.type == "started" or st.type == "unstarted") then
			table.insert(pending, el("div", "t-row", tmp, { class = "lt-t-row" }, {
				el("button", "t-glyph", "glyph", { class = "lt-t-glyph", attrs = { ["data-kind"] = st.type } }),
				el("div", "t-text", "text", { class = "lt-t-text" }, {
					el("div", "t-name", "name", { class = "lt-t-name", text = c.title }),
					el("div", "t-meta", "meta", { class = "lt-t-meta" }, { el("span", "t-state", "state", { class = "lt-t-state", text = "Creating…" }) }),
				}),
			}))
		end
	end
	local left: { Node } = {
		el("div", "t-head", "head", { class = "lt-t-head" }, {
			el("span", "t-title", "title", { class = "lt-t-title", text = "Issues" }),
			el("span", "t-sub", "sub", { class = "lt-t-sub", text = #g.open .. " open" }),
		}),
		el("div", "t-add", "add", { class = "lt-t-add", attrs = { ["data-focus"] = flag(state.addFocus) } }, {
			el("span", "t-add-circle", "circle", { class = "lt-t-add-circle" }),
			Field.node("input", { key = "field", role = ROLE .. "t-input", class = "lt-t-input", placeholder = "Add an issue" }, state.add, "", ADD_FIELD),
		}),
		rows("rows", g.open, pending),
	}
	for _, grp in { { key = "backlog", name = "Backlog", issues = g.backlog, open = state.groupsOpen.backlog }, { key = "done", name = "Done", issues = g.done, open = state.groupsOpen.done } } do
		if #grp.issues > 0 then
			table.insert(left, el("button", "t-group", "g-" .. grp.key, {
				class = "lt-t-group",
				text = grp.name .. " (" .. #grp.issues .. ")",
				attrs = { ["data-open"] = flag(grp.open), ["aria-expanded"] = if grp.open then "true" else "false" },
				actions = { click = "tgroup=" .. grp.key },
			}))
			if grp.open then
				table.insert(left, rows("rows-" .. grp.key, grp.issues, {}))
			end
		end
	end
	local kids: { Node } = { el("div", "t-left", "left", { class = "lt-t-left" }, left) }
	local dt = state.detail
	local issue = dt and find(state, dt.id)
	if dt and issue then
		-- As the issue view does: Linear's values flow into every field the caret is not in.
		local stateId, title = Model.effective(issue, state.overlay)
		Detail.refresh(dt, issue, stateId or issue.state.id, title, state.overlay[dt.id] == nil)
		local order, pos = taskOrder(state), 0
		for i, it in order do
			if it.id == dt.id then
				pos = i
			end
		end
		local chat = chatOf(state, dt.id)
		local m = state.menu
		table.insert(kids, Detail.card(dt, issue, ctxOf(state), {
			agent = if chat then { kind = chat.kind, line = chat.text, title = chat.tip } else nil,
			chat = chatState(state, dt.id),
			pos = pos,
			total = #order,
			menu = m ~= nil and m.id == dt.id and m.anchor == CARD_MORE,
		}))
	end
	return el("div", "tasks", "tasks", { class = "lt-tasks" }, kids)
end

local function tab(state: State, name: ViewName, text: string): Node
	local on = state.view == name
	return el("button", "tab", name, { class = "lt-tab", text = text, attrs = { ["data-on"] = flag(on), ["aria-pressed"] = if on then "true" else "false" }, actions = { click = "view=" .. name } })
end

-- The auto-start chip: off, held by the budget gate, or busy/max slots.
local function autoChip(state: State): Node
	local settings = Model.autoSettings(kvGet("linear-todo.auto"))
	local on = settings.on
	local b = state.budget
	local hold = on and b ~= nil and b.blocked
	local text, title
	if not on then
		text, title = "Auto · off", "Auto-start is off; click to start your Issues labelled agent on their own"
	elseif not autoFolder(state) then
		text, title = "Auto · no folder", "Auto-start waits for this team's project folder: Start one issue from a Tasks View card with its Project picked"
	elseif hold then
		text, title = "Auto · budget", (b and b.reason) or "Budget limit reached"
	else
		text, title = "Auto · " .. Model.busySlots(linkedStates(state)) .. "/" .. settings.max, "Auto-start is on; click to turn it off"
	end
	return el("button", "auto", "auto", {
		class = "lt-tab lt-auto",
		text = text,
		title = title,
		attrs = { ["data-on"] = flag(on), ["data-hold"] = flag(hold) },
		actions = { click = "auto-toggle" },
	})
end

-- The header's chat summary: one toggle per chat kind with how many of the Issues shown (after
-- Mine, before this filter) have it; a zero count shows only while it is the active filter.
local function chatChips(state: State): { Node }
	local counts = Model.chatCounts(chatKinds(state), Model.list(columnsOf(state, true)))
	local out: { Node } = {}
	for _, kind in Model.CHAT_KINDS do
		local n, on = counts[kind] or 0, state.chatFilter == kind
		if n > 0 or on then
			local label = Model.chatLabel(kind) or kind
			table.insert(out, el("button", "chatsum", kind, {
				class = "lt-tab lt-chatsum",
				text = n .. " " .. label,
				title = if on then "Showing only issues whose chat reads " .. label .. "; click to show all" else "Show only issues whose chat reads " .. label,
				attrs = { ["data-kind"] = kind, ["data-on"] = flag(on), ["aria-pressed"] = if on then "true" else "false" },
				actions = { click = "chat-filter=" .. kind },
			}))
		end
	end
	return out
end

local function header(state: State, count: number): { Node }
	local s = setupOf()
	local status: Node
	if state.loading then
		status = el("span", "status", "status", { class = "lt-sync" }, { ui.node("spinner", { style = "dots" }) })
	else
		local at = state.fetchedAt
		local ok, hm = pcall(os.date, "%H:%M", at)
		status = el("span", "status", "status", { class = "lt-sync", text = if at and ok and type(hm) == "string" then "Synced " .. hm else "" })
	end
	local out: { Node } = {
		el("div", "head", "head", { class = "lt-head" }, {
			el("button", "ws", "ws", {
				class = "lt-ws lt-ws-button",
				title = "Switch workspace",
				attrs = { ["data-open"] = flag(state.switcher) },
				actions = { click = "ws-pop" },
			}, if s and s.orgName then {
				wsAvatar(s, "avatar"),
				el("span", "ws-name", "name", { class = "lt-ws-name", text = s.orgName }),
				el("span", "ws-team", "team", { class = "lt-ws-team", text = s.teamKey .. " ▾" }),
			} else { el("span", "ws-name", "name", { class = "lt-ws-name", text = if s then s.teamKey .. " ▾" else "Linear ▾" }) }),
			el("div", "tabs", "tabs", { class = "lt-tabs" }, { tab(state, "kanban", "Kanban"), tab(state, "list", "List"), tab(state, "tasks", "Tasks") }),
			el("button", "chats", "chats", { class = "lt-tab", text = "Chats", title = "Open the Chats board", actions = { click = "chats-board" } }),
			el("button", "mine", "mine", {
				class = "lt-tab lt-mine",
				text = "Mine",
				title = if state.mine then "Showing your issues; click for the whole team" else "Show only your issues",
				attrs = { ["data-on"] = flag(state.mine), ["aria-pressed"] = if state.mine then "true" else "false" },
				actions = { click = "mine" },
			}),
			Field.node("input", { key = "search", role = ROLE .. "search", placeholder = "Search", title = "Search titles and IDs (/)" }, state.search, "", SEARCH_FIELD),
			el("div", "size", "size", {
				class = "lt-tabs lt-size",
				hidden = state.view ~= "kanban",
				title = "Card width: " .. (if state.cardW then state.cardW .. " ch" else "fill") .. "; height: " .. state.cardH .. " title lines",
			}, {
				el("span", "size-label", "wl", { class = "lt-size-label", text = "W" }),
				el("button", "size-btn", "w-", { class = "lt-tab", text = "−", aria = "Narrower cards", actions = { click = "size=w-" } }),
				el("button", "size-btn", "w+", { class = "lt-tab", text = "+", aria = "Wider cards", actions = { click = "size=w+" } }),
				el("span", "size-label", "hl", { class = "lt-size-label", text = "H" }),
				el("button", "size-btn", "h-", { class = "lt-tab", text = "−", aria = "Shorter cards", actions = { click = "size=h-" } }),
				el("button", "size-btn", "h+", { class = "lt-tab", text = "+", aria = "Taller cards", actions = { click = "size=h+" } }),
				el("button", "size-btn", "reset", { class = "lt-tab", text = "Auto", aria = "Default card size", actions = { click = "size=reset" } }),
			}),
			autoChip(state),
			el("div", "chatsums", "chatsums", { class = "lt-chatsums" }, chatChips(state)),
			el("span", "count", "count", { class = "lt-count", text = tostring(count) }),
			el("span", "spacer", "sp", { class = "lt-spacer" }),
			el("button", "new", "new", { class = "lt-new", text = "+ New issue", aria = "New issue", title = "New issue (c)", actions = { click = "new" } }),
			status,
			el("button", "refresh", "sync", { class = "lt-refresh", text = "↻", aria = "Sync now", title = "Sync now", actions = { click = "sync" } }),
		}),
	}
	if state.error then
		table.insert(out, el("div", "error", "error", { class = "lt-error", tone = "error", text = state.error }))
	end
	return out
end

-- The workspace dropdown under the header's workspace button: each workspace (1–9 pick
-- one while it is open), then "Add workspace…".
local function switcher(state: State): Node
	local s = setupOf()
	local rows: { Node } = { el("div", "ws-section", "title", { class = "lt-ws-section", text = "Switch workspace" }) }
	for i, w in workspaces() do
		local kids: { Node } = {
			wsAvatar(w, "avatar"),
			el("span", "pop-label", "label", { class = "lt-pop-label", text = w.orgName }),
			el("span", "pop-hint", "team", { class = "lt-pop-hint", text = w.teamKey }),
		}
		if s and s.orgId == w.orgId then
			table.insert(kids, el("span", "pop-on", "on", { class = "lt-pop-on", text = "✓" }))
		end
		if i <= 9 then
			table.insert(kids, el("span", "pop-hint", "n", { class = "lt-pop-hint lt-ws-n", text = tostring(i) }))
		end
		table.insert(rows, el("button", "pop-row", "w" .. i, { class = "lt-pop-row", actions = { click = "ws=" .. w.orgId } }, kids))
	end
	table.insert(rows, el("div", "ws-section", "more", { class = "lt-ws-section", text = "Workspaces" }))
	table.insert(rows, el("button", "pop-row", "add", { class = "lt-pop-row", actions = { click = "ws-add" } }, {
		el("span", "pop-label", "label", { class = "lt-pop-label", text = "Add workspace…" }),
	}))
	table.insert(rows, el("button", "pop-row", "cleanup", { class = "lt-pop-row", actions = { click = "cleanup" } }, {
		el("span", "pop-label", "label", { class = "lt-pop-label", text = "Clean up worktrees…" }),
	}))
	return {
		k = "overlay",
		p = { key = "switcher", role = ROLE .. "switcher", aria = "Linear workspaces", anchor = { node = "main.head.ws", side = "below" }, size = "sm" },
		c = { el("div", "pop-list", "list", { class = "lt-pop-list" }, rows) },
	} :: any
end

-- The bulk bar: how many issues are ticked, their Status/Priority/Assignee/Labels lists, cancel, Start (2+) and clear.
local function bulkBar(state: State, n: number): Node
	local armed = state.confirm == BULK
	local open = state.bulk and state.bulk.d.pop and state.bulk.d.pop.kind
	local function list(kind: BulkKind, text: string): Node
		return el("button", "bulk-btn", kind, {
			class = "lt-bulk-btn",
			text = text .. " ▾",
			attrs = { ["data-open"] = flag(open == kind) },
			actions = { click = "bulk-pop=" .. kind },
		})
	end
	local kids = {
		el("span", "bulk-count", "count", { class = "lt-bulk-count", text = n .. " selected" }),
		list("status", "Status"),
		list("priority", "Priority"),
		list("assignee", "Assignee"),
		list("labels", "Labels"),
		el("button", "bulk-btn", "cancel", {
			class = "lt-bulk-btn lt-del",
			text = if armed then "Cancel " .. n .. "?" else "Cancel issues",
			title = if armed then "Click again to cancel " .. n .. (if n == 1 then " issue" else " issues") else "Move the selected issues to Canceled",
			attrs = { ["data-confirm"] = flag(armed) },
			actions = { click = "bulk-cancel" },
		}),
		el("span", "spacer", "sp", { class = "lt-spacer" }),
		el("button", "bulk-btn", "clear", { class = "lt-bulk-btn", text = "×", aria = "Clear selection", title = "Clear selection (Esc)", actions = { click = "unpick" } }),
	}
	if n >= 2 then
		-- Before the × at the end.
		local beforeClear = #kids
		table.insert(kids, beforeClear, el("button", "start", "start", {
			class = "lt-start",
			text = "▷ Start",
			aria = "Start in omp",
			title = "Start each selected issue in its own new omp chat",
			actions = { click = "bulk-start" },
		}))
	end
	return el("div", "bulk", "bulk", { class = "lt-bulk" }, kids)
end

-- The context menu under its row or card: its entries, the list drilled into with a Back row, or
-- the open chats with a Back row; or the Start dropdown.
local function menuView(state: State, m: Menu): Node
	local at = menuAnchor(state, m)
	local c = m.choice
	local back = el("button", "pop-row", "back", { class = "lt-pop-row lt-menu-back", text = "‹ Back", actions = { click = "menu-back" } })
	if c then
		return Create.popover(c.d, ctxOf(state), at, back)
	end
	local issue = find(state, m.id)
	local what = if #m.ids > 1 then #m.ids .. " issues" else (issue and issue.identifier or "")
	local rows: { Node } = {}
	if m.chats then
		table.insert(rows, back)
	end
	table.insert(rows, el("div", "ws-section", "title", { class = "lt-ws-section", text = if m.chats then "Send " .. what .. " to" else what }))
	for i, it in menuItems(state, m) do
		if it.key == "sep" then
			table.insert(rows, el("div", "menu-sep", "sep" .. i, { class = "lt-menu-sep" }))
			continue
		end
		local kids: { Node } = {}
		local ch = it.chat
		if ch and ch.icon then
			table.insert(kids, { k = "icon", p = { name = ch.icon, key = "icon" } } :: any)
		end
		if ch and ch.meta then
			table.insert(kids, el("span", "chat-text", "text", { class = "lt-chat-text" }, {
				el("span", "pop-label", "label", { class = "lt-pop-label", text = it.text }),
				el("span", "chat-meta", "meta", { class = "lt-chat-meta", text = ch.meta }),
			}))
		else
			table.insert(kids, el("span", "pop-label", "label", { class = "lt-pop-label", text = it.text }))
		end
		if it.hint or it.sub then
			table.insert(kids, el("span", "pop-hint", "hint", { class = "lt-pop-hint", text = if it.sub then "▸" else it.hint }))
		end
		table.insert(rows, el("button", "pop-row", it.key, {
			class = "lt-pop-row",
			attrs = {
				["data-cursor"] = flag(i == m.cursor),
				["data-danger"] = flag(it.danger == true),
				["data-confirm"] = flag(it.key == "cancel" and m.armed),
				["data-chat"] = flag(ch ~= nil and ch.meta ~= nil),
				["data-state"] = ch and ch.state,
			},
			actions = { click = "menu-run=" .. it.key },
		}, kids))
	end
	return {
		k = "overlay",
		p = { key = "menu", role = ROLE .. "menu", aria = "Issue actions", anchor = { node = at, side = "below" }, size = "sm" },
		c = { el("div", "pop-list", "list", { class = "lt-pop-list" }, rows) },
	} :: any
end

-- A hint or the undo offer, then the bulk bar while issues are ticked (not over the issue view).
local function dock(state: State): Node?
	local function ident(id: string?): string
		local issue = find(state, id)
		return if issue then issue.identifier else "issue"
	end
	local kids: { Node } = {}
	if state.confirm and state.confirm ~= BULK then
		table.insert(kids, el("div", "hint", "hint", { class = "lt-hint", text = "Press Delete again to cancel " .. ident(state.confirm) }))
	elseif state.lift then
		local target = Model.stateById(state.states, state.dropState)
		local to = if target then " to " .. target.name else ""
		table.insert(kids, el("div", "hint", "hint", { class = "lt-hint", text = "Moving " .. ident(state.lift) .. to .. " — click a State or press Enter · Esc cancels" }))
	else
		local u = fresh(state)
		if u then
			table.insert(kids, el("div", "undo", "undo", { class = "lt-undo" }, {
				el("span", "undo-label", "label", { class = "lt-undo-label", text = u.label }),
				el("button", "undo-btn", "btn", { class = "lt-undo-btn", text = "Undo", aria = "Undo", actions = { click = "undo" } }),
			}))
		end
	end
	local n = if state.detail and not state.detail.card then 0 else #pickedIds(state)
	if n > 0 then
		table.insert(kids, bulkBar(state, n))
	end
	return if #kids > 0 then region("dock", kids) else nil
end

-- Keeps the workspace menu: a board without its key is where "Add workspace…" is needed.
local function empty(state: State, kids: { Node }, text: string): BlockView
	table.insert(kids, el("div", "empty", "empty", { class = "lt-empty", text = text }))
	return { main = region("main", kids), layer = if state.switcher then region("layer", { Create.scrim("ws-pop"), switcher(state) }) else nil }
end

local function view(state: State): BlockView
	expireAgents(state)
	local cl = state.cleanup
	if cl then
		return { main = region("main", Cleanup.view(cl)) }
	end
	local dt = state.detail
	local opened = dt and find(state, dt.id)
	if dt and opened and not dt.card then
		-- Linear's values flow into every field the caret is not in (and into the chips while
		-- no write to the issue is in flight).
		local stateId, title = Model.effective(opened, state.overlay)
		Detail.refresh(dt, opened, stateId or opened.state.id, title, state.overlay[dt.id] == nil)
		local c = ctxOf(state)
		local list, pos = Model.list(columnsOf(state)), 0
		for i, it in list do
			if it.id == dt.id then
				pos = i
			end
		end
		local m = state.menu
		return {
			main = region("main", Detail.view(dt, opened, c, pos, #list, if not m then nil elseif m.split then "split" else "more", chatState(state, dt.id))),
			dock = dock(state),
			layer = if state.draft then region("layer", Create.view(state.draft, c))
				elseif dt.d.pop then region("layer", { Create.scrim("cm-unpop"), Create.popover(dt.d, c) })
				elseif m then region("layer", { Create.scrim("menu-close"), menuView(state, m) })
				else nil,
		}
	end
	local cols = columnsOf(state)
	if dt and not (dt.card and visible(cols, dt.id)) then
		-- The issue left the board (canceled here or elsewhere, moved out by a sync, or hidden by Mine).
		state.detail, dt = nil, nil
	end
	if state.menu and not visible(cols, state.menu.id) then
		-- Its issue left the board (canceled, or moved out by a sync).
		state.menu = nil
	end
	local kids = header(state, #Model.list(cols))
	if not state.teamId then
		return empty(state, kids, "No Linear workspace yet. Run Linear: add workspace and paste a personal API key.")
	elseif not state.key then
		return empty(state, kids, if state.noKey then "The Linear API key for this workspace is missing from the keychain. Open the workspace menu above and choose Add workspace… to paste it again." else "Connecting…")
	elseif #cols == 0 then
		return empty(state, kids, if state.loading then "Loading…" else "No workflow states loaded yet.")
	end
	local liftState = stateIdOf(state, state.lift)
	if state.view == "tasks" then
		table.insert(kids, tasksView(state, cols, liftState))
	else
		local list = state.view == "list"
		local cell = list and next(chatKinds(state)) ~= nil
		local nodes: { Node } = {}
		for _, col in cols do
			table.insert(nodes, column(state, col, liftState, list, cell))
		end
		if list then
			table.insert(kids, el("div", "rows", "rows", { class = "lt-listview" }, nodes))
		else
			table.insert(kids, el("div", "board", "board", { class = "lt-board" }, nodes))
		end
	end
	local d = state.draft
	local layer = if d then region("layer", Create.view(d, ctxOf(state)))
		elseif state.switcher then region("layer", { Create.scrim("ws-pop"), switcher(state) })
		elseif dt and dt.d.pop then region("layer", { Create.scrim("cm-unpop"), Create.popover(dt.d, ctxOf(state), Detail.popAt(dt)) })
		elseif state.bulk then region("layer", { Create.scrim("cm-unpop"), Create.popover(state.bulk.d, ctxOf(state)) })
		elseif state.menu then region("layer", { Create.scrim("menu-close"), menuView(state, state.menu) })
		else nil
	return { main = region("main", kids), dock = dock(state), layer = layer }
end

-- Block ---------------------------------------------------------------------

tern.block.define("board", {
	features = { "edit", "undo" },

	init = function(cx: BlockCx, _args: { string }, _saved: any): State
		local v = kvGet("linear-todo.view")
		local state: State = {
			cx = cx,
			gen = 0,
			poll = 0,
			edits = 0,
			fetchSeq = 0,
			fetchApplied = 0,
			issues = {},
			states = {},
			overlay = {},
			creating = {},
			keys = {},
			switcher = false,
			adding = false,
			starting = false,
			listing = false,
			sending = false,
			loading = false,
			failures = 0,
			view = if v == "list" or v == "tasks" then v else "kanban",
			mine = kvGet("linear-todo.mine") == true,
			cardH = 2,
			folded = {},
			picked = {},
			agents = {},
			add = Field.new("", false, 255),
			addFocus = false,
			search = Field.new("", false, 100),
			searchFocus = false,
			groupsOpen = { backlog = false, done = false },
			modelsLoading = false,
			focusing = false,
			agentsSeen = false,
			budgetLoading = false,
			ciAt = {},
			ci = {},
			prDone = {},
			prOpen = {},
		}
		local size = kvGet("linear-todo.size")
		if type(size) == "table" then
			state.cardW = if type(size.w) == "number" then size.w else nil
			state.cardH = if type(size.h) == "number" then size.h else 2
		end
		-- Copied key by key: stored tables may be read-only.
		local folded = kvGet("linear-todo.folded")
		for id, on in (if type(folded) == "table" then folded else {}) do
			if on == true then
				state.folded[id] = true
			end
		end
		local ci = kvGet("linear-todo.ci")
		for id, e in (if type(ci) == "table" then ci else {}) do
			if type(e) == "table" and type(e.rounds) == "number" then
				state.ci[id] = {
					rounds = e.rounds,
					sha = if type(e.sha) == "string" then e.sha else nil,
					blocked = if type(e.blocked) == "string" then e.blocked else nil,
				}
			end
		end
		local s = setupOf()
		if s then
			state.teamId = s.teamId
			state.issues, state.states = cached(s.teamId)
			local st = kvGet("linear-todo.status")
			if type(st) == "table" and st.ok and type(st.at) == "number" then
				state.fetchedAt = st.at
			end
		end
		return state
	end,

	title = function(state: State): string?
		if state.adding then
			return Model.ADD_TITLE
		elseif state.starting then
			return Model.START_TITLE
		elseif state.sending then
			return Model.SEND_TITLE
		elseif state.listing then
			return Model.CHATS_TITLE
		elseif state.focusing then
			return Model.FOCUS_TITLE
		elseif state.teamId and not state.key then
			return Model.KEY_TITLE
		end
		local s = setupOf()
		return "Linear · " .. (if s and s.teamKey then (s.orgName or "") .. " · " .. s.teamKey else "not set up")
	end,

	view = function(state: State, _cx: BlockCx): BlockView
		return view(state)
	end,

	key = onKey,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		local d = state.draft
		if d and (ev.ev == "edit" or ev.ev == "undo" or ev.ev == "focus") then
			local was = d.focus
			Create.event(d, ev)
			-- A click into the description editor reports focus without taking Tern's caret off
			-- the title, so a later click on the title sent nothing. Move the caret explicitly.
			if d.focus and d.focus ~= was then
				Create.focus(d, d.focus, cx)
			end
			return
		end
		-- The Tasks View's add field. Its focus also reaches the card below, which saves the
		-- field the caret left.
		local add, search = state.add, state.search
		if (ev.ev == "edit" or ev.ev == "undo") and ev.id ~= nil and ev.id == search.id then
			if ev.ev == "edit" then
				Field.apply_edit(search, ev)
			else
				Field.undo_step(search, false)
			end
			return
		end
		if ev.ev == "focus" then
			state.searchFocus = ev.id ~= nil and ev.id == search.id
			state.addFocus = ev.id ~= nil and ev.id == add.id
		elseif (ev.ev == "edit" or ev.ev == "undo") and ev.id ~= nil and ev.id == add.id then
			if ev.ev == "edit" then
				Field.apply_edit(add, ev)
			else
				Field.undo_step(add, false)
			end
			return
		end
		-- The search box of the bulk bar's or the menu's list.
		local c = state.bulk or (state.menu and state.menu.choice)
		if c and (ev.ev == "edit" or ev.ev == "undo" or ev.ev == "focus") then
			Create.event(c.d, ev)
			return
		end
		local dt = state.detail
		if dt and (ev.ev == "edit" or ev.ev == "undo" or ev.ev == "focus") then
			local mine, left = Detail.event(dt, ev)
			if left then
				runDetail(state, dt, left)
			end
			-- ⌃Z/⌘Z outside the fields arrives as an id-less "undo": the board's one-step undo.
			if not mine and ev.ev == "undo" then
				act(state, "undo", "", cx)
			end
			return
		end
		local e = state.edit
		if ev.ev == "edit" or ev.ev == "undo" then
			if e and ev.id == e.field.id then
				if ev.ev == "undo" then
					Field.undo_step(e.field, false)
				else
					Field.apply_edit(e.field, ev)
				end
			elseif ev.ev == "undo" and not e then
				-- The "undo" feature turns ⌃Z/⌘Z into this event, so it never reaches `key`.
				act(state, "undo", "", cx)
			end
			return
		end
		if ev.ev == "focus" then
			if e and ev.id ~= e.field.id then
				endEdit(state, false)
			end
			return
		end
		-- A tick box: Shift extends the selection from the last one ticked.
		if ev.ev == "change" and ev.name == "pick" and type(ev.value) == "string" then
			local mods = if type(ev.mods) == "table" then ev.mods else {}
			act(state, if table.find(mods, "shift") then "pick-range" else "pick", ev.value, cx)
			return
		end
		if ev.ev ~= "action" or type(ev.act) ~= "string" then
			return
		end
		local value = if type(ev.value) == "string" then ev.value else ""
		-- From the window half: one row per chat, linked to an issue by id or (adopted) by identifier.
		if ev.act == "agents" then
			local now = nowSec()
			state.agentsAt = now
			local byIdent: { [string]: string } = {}
			for _, issue in state.issues do
				if type(issue.identifier) == "string" then
					byIdent[issue.identifier] = issue.id
				end
			end
			local function str(v: any): string?
				return if type(v) == "string" then v else nil
			end
			local groups: { [string]: { any } } = {}
			for _, r in (if type(ev.agents) == "table" then ev.agents else {}) do
				if type(r) ~= "table" or type(r.state) ~= "string" then
					continue
				end
				-- An identifier that is no issue of this board ("UTF-8") is dropped.
				local id = if type(r.issue) == "string" then r.issue elseif type(r.ident) == "string" then byIdent[r.ident] else nil
				local pane = if type(r.pane) == "number" then r.pane else nil
				local ended = if type(r.ended) == "number" then r.ended else nil
				if not id or not (pane or ended) then
					continue
				end
				if ended then
					-- A closed chat of a done or canceled issue is not shown.
					local issue = find(state, id)
					local stateId = if issue then Model.effective(issue, state.overlay) else nil
					local st = Model.stateById(state.states, stateId)
					if st and (st.type == "completed" or st.type == "canceled") then
						continue
					end
				end
				local rows = groups[id] or {}
				groups[id] = rows
				table.insert(rows, {
					pane = pane,
					state = r.state,
					cwd = str(r.cwd),
					unseen = r.unseen == true,
					failed = r.failed == true,
					adopted = r.adopted == true,
					error = str(r.error),
					ended = ended,
					resume = r.resume == true,
					key = str(r.key),
				})
			end
			local agents: { [string]: Agent } = {}
			for id, rows in groups do
				local r, also = Model.chatPick(rows)
				if r then
					local old = state.agents[id]
					agents[id] = {
						pane = r.pane,
						state = r.state,
						-- The time in this state runs on while the same chat stays in it.
						since = if old and old.pane == r.pane and old.state == r.state then old.since else now,
						cwd = r.cwd,
						unseen = r.unseen,
						failed = r.failed,
						adopted = r.adopted,
						error = r.error,
						ended = r.ended,
						resume = r.resume,
						key = r.key,
						also = also,
					}
				end
			end
			state.agents = agents
			state.agentsSeen = true
			return
		elseif ev.act == "auto-changed" then
			state.cx:render()
			autoTick(state)
			return
		elseif ev.act == "focused" then
			state.focusing = false
			return
		end
		-- From the window half: the open chats "Send to chat" asked for.
		if ev.act == "chats" then
			if state.listing and type(ev.chats) == "table" then
				local chats: { Chat } = {}
				local function str(v: any): string?
					return if type(v) == "string" then v else nil
				end
				for _, ch in ev.chats do
					if type(ch) == "table" and type(ch.label) == "string" and (type(ch.pane) == "number" or ch.pane == "carly") then
						table.insert(chats, { pane = ch.pane, label = ch.label, meta = str(ch.meta), icon = str(ch.icon), state = str(ch.state) })
					end
				end
				state.chats = chats
			end
			state.listing = false
			return
		end
		-- From the window half: `value` is the Setup's team id, `key` the API key; never log this event.
		if ev.act == "nokey" then
			state.noKey = true
			return
		end
		if ev.act == "key" then
			state.noKey = false
			if value == "" then
				state.key, state.teamId, state.issues, state.states, state.keys = nil, nil, {}, {}, {}
				resetBoard(state)
				state.gen += 1
				state.poll += 1
				return
			end
			if type(ev.keys) == "table" then
				state.keys = ev.keys
			end
			connect(state, value, if type(ev.key) == "string" and ev.key ~= "" then ev.key else nil)
			return
		end
		act(state, ev.act, value, cx)
	end,
})
