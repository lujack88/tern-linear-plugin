--!strict
-- Pure board model: States, columns, overlays and presentation helpers. No tern calls besides JSON decoding.

local M = {}

export type Overlay = { stateId: string?, title: string?, gone: boolean? }
export type Column = { state: any, issues: { any } }
export type Opts = { mine: string?, only: { [string]: boolean }?, query: string? }

-- Board order of the visible State types; canceled, duplicate and triage have no column.
local TYPE_ORDER = { backlog = 1, unstarted = 2, started = 3, completed = 4 }

-- Visible States in board order: by type, then Linear's `position`.
function M.visibleStates(states: { any }): { any }
	local out: { any } = {}
	for _, s in states do
		if TYPE_ORDER[s.type] then
			table.insert(out, s)
		end
	end
	table.sort(out, function(a: any, b: any): boolean
		local ta, tb = TYPE_ORDER[a.type], TYPE_ORDER[b.type]
		if ta ~= tb then
			return ta < tb
		end
		local pa, pb = a.position or 0, b.position or 0
		if pa ~= pb then
			return pa < pb
		end
		return (a.name or "") < (b.name or "")
	end)
	return out
end

function M.stateById(states: { any }, id: string?): any
	for _, s in states do
		if s.id == id then
			return s
		end
	end
	return nil
end

-- The lowest-positioned canceled State: where "cancel" moves an issue.
function M.cancelState(states: { any }): string?
	local best: any = nil
	for _, s in states do
		if s.type == "canceled" and (best == nil or (s.position or 0) < (best.position or 0)) then
			best = s
		end
	end
	return best and best.id
end

-- Overlay wins over the issue: an optimistic local move/rename, or gone when Linear dropped it.
function M.effective(issue: any, overlay: { [string]: Overlay }?): (string?, string, boolean)
	local o = if overlay then overlay[issue.id] else nil
	local stateId = (o and o.stateId) or (issue.state and issue.state.id)
	local title = (o and o.title) or issue.title
	return stateId, title, (o and o.gone == true) or false
end

-- Priority rank: 1 Urgent … 4 Low, everything else (0 = none) last.
local function rank(p: any): number
	if type(p) == "number" and p >= 1 and p <= 4 then
		return p
	end
	return 5
end

local function before(a: any, b: any): boolean
	local ra, rb = rank(a.priority), rank(b.priority)
	if ra ~= rb then
		return ra < rb
	end
	local ua, ub = a.updatedAt or "", b.updatedAt or ""
	if ua ~= ub then
		return ua > ub
	end
	return (a.identifier or "") < (b.identifier or "")
end

-- Whether `issue` matches the search `query`: each of its words is in the identifier ("FIX-192",
-- so "192" too) or the title, ignoring case.
function M.issueMatches(issue: any, query: string): boolean
	local hay = string.lower(tostring(issue.identifier or "") .. " " .. tostring(issue.title or ""))
	for word in string.gmatch(string.lower(query), "%S+") do
		if not string.find(hay, word, 1, true) then
			return false
		end
	end
	return true
end

-- One column per visible State, in board order; `opts.mine` keeps only that assignee's issues,
-- `opts.only` only the issues whose id it holds, `opts.query` only those the search matches.
function M.columns(issues: { any }, states: { any }, overlay: { [string]: Overlay }?, opts: Opts?): { Column }
	local mine = opts and opts.mine
	local only = opts and opts.only
	local query = opts and opts.query
	local cols: { Column } = {}
	local byId: { [string]: { any } } = {}
	for _, s in M.visibleStates(states) do
		local col: Column = { state = s, issues = {} }
		table.insert(cols, col)
		byId[s.id] = col.issues
	end
	for _, issue in issues do
		local stateId, _, gone = M.effective(issue, overlay)
		local list = if stateId then byId[stateId] else nil
		local a = issue.assignee
		if list and not gone and (not mine or (type(a) == "table" and a.id == mine)) and (not only or only[issue.id] == true) and (not query or M.issueMatches(issue, query)) then
			table.insert(list, issue)
		end
	end
	for _, col in cols do
		table.sort(col.issues, before)
	end
	return cols
end

-- Deepest indentation of a sub-issue row; deeper descendants stay at this depth.
local MAX_DEPTH = 3

-- A List row's place in the sub-issue tree: `depth` 0 is top level; `last` marks its parent's last
-- shown child (the rounded elbow); `rails[k]` (k < depth) whether the connector line of the
-- ancestor at depth k runs on past this row to a later sibling.
export type Tree = { depth: number, last: boolean, rails: { boolean } }

local function parentId(issue: any): string?
	local p = issue.parent
	return if type(p) == "table" and type(p.id) == "string" then p.id else nil
end

-- One List group's rows: `issues` (sorted) with every sub-issue whose parent is in the same group
-- moved right after that parent, siblings in their sorted order, recursively; and each id's Tree.
-- A sub-issue whose parent is not in `issues` stays where it sorted, at depth 0.
function M.nest(issues: { any }): ({ any }, { [string]: Tree })
	local here: { [string]: boolean } = {}
	for _, issue in issues do
		here[issue.id] = true
	end
	local kids: { [string]: { any } } = {}
	local roots: { any } = {}
	for _, issue in issues do
		local p = parentId(issue)
		if p and p ~= issue.id and here[p] then
			kids[p] = kids[p] or {}
			table.insert(kids[p], issue)
		else
			table.insert(roots, issue)
		end
	end
	local out: { any } = {}
	local tree: { [string]: Tree } = {}
	local function visit(issue: any, depth: number, last: boolean, rails: { boolean })
		if tree[issue.id] then
			return
		end
		tree[issue.id] = { depth = math.min(depth, MAX_DEPTH), last = last, rails = rails }
		table.insert(out, issue)
		local list = kids[issue.id]
		if not list then
			return
		end
		local sub = table.clone(rails)
		if depth >= 1 and depth < MAX_DEPTH then
			table.insert(sub, not last)
		end
		for i, c in list do
			visit(c, depth + 1, i == #list, sub)
		end
	end
	for _, issue in roots do
		visit(issue, 0, false, {})
	end
	-- A parent loop has no root: start it at its first member rather than drop it.
	for _, issue in issues do
		visit(issue, 0, false, {})
	end
	return out, tree
end

-- The List View's rows top to bottom: every column's issues nested, groups in board order.
function M.list(cols: { Column }): { any }
	local out: { any } = {}
	for _, col in cols do
		for _, issue in (M.nest(col.issues)) do
			table.insert(out, issue)
		end
	end
	return out
end

-- State types whose sub-issues count as done: canceled ones too, as nothing is left to do on them.
local CLOSED = { completed = true, canceled = true, duplicate = true }

-- An issue's sub-issue progress: done and total (0 without sub-issues; Linear sends up to 50).
function M.progress(issue: any): (number, number)
	local c = issue.children
	local nodes = if type(c) == "table" and type(c.nodes) == "table" then c.nodes else {}
	local done = 0
	for _, n in nodes do
		if type(n.state) == "table" and CLOSED[n.state.type] then
			done += 1
		end
	end
	return done, #nodes
end

-- The ids of `list` from `a` to `b` inclusive, in list order either way (a Shift-click range);
-- just `b` when `a` is not in the list, nothing when `b` is not.
function M.range(list: { any }, a: string, b: string): { string }
	local ia: number?, ib: number? = nil, nil
	for i, x in list do
		if x.id == a then
			ia = i
		end
		if x.id == b then
			ib = i
		end
	end
	if not ib then
		return {}
	elseif not ia then
		return { b }
	end
	local out: { string } = {}
	for i = math.min(ia, ib), math.max(ia, ib) do
		table.insert(out, list[i].id)
	end
	return out
end

-- Index of the column holding `stateId`, or nil.
function M.columnIndex(cols: { Column }, stateId: string?): number?
	for i, col in cols do
		if col.state.id == stateId then
			return i
		end
	end
	return nil
end

function M.prioClass(p: number?): string
	if type(p) == "number" and p == math.floor(p) and p >= 1 and p <= 4 then
		return "p" .. p
	end
	return "p0"
end

-- Hue buckets of an "#rrggbb" label colour; low saturation reads as gray.
function M.labelClass(hex: string?): string
	if type(hex) ~= "string" then
		return "gray"
	end
	local rh, gh, bh = string.match(string.lower(hex), "^#(%x%x)(%x%x)(%x%x)$")
	if not rh or not gh or not bh then
		return "gray"
	end
	local r = tonumber(rh, 16) :: number / 255
	local g = tonumber(gh, 16) :: number / 255
	local b = tonumber(bh, 16) :: number / 255
	local max = math.max(r, g, b)
	local min = math.min(r, g, b)
	local d = max - min
	-- Chroma over (max + min); unlike the |2l-1| form it reads washed-out tints as gray.
	local s = if max + min > 0 then d / (max + min) else 0
	local h = 0
	if d > 0 then
		if max == r then
			h = ((g - b) / d) % 6
		elseif max == g then
			h = (b - r) / d + 2
		else
			h = (r - g) / d + 4
		end
		h *= 60
	end
	if s < 0.15 then
		return "gray"
	end
	if h < 15 or h >= 345 then
		return "red"
	elseif h < 45 then
		return "orange"
	elseif h < 70 then
		return "yellow"
	elseif h < 160 then
		return "green"
	elseif h < 195 then
		return "teal"
	elseif h < 245 then
		return "blue"
	elseif h < 290 then
		return "purple"
	end
	return "pink"
end

function M.initials(name: string?): string
	if type(name) ~= "string" then
		return "?"
	end
	local first, second = string.match(name, "^%s*(%S+)%s+(%S+)")
	if first and second then
		return string.upper(string.sub(first, 1, 1) .. string.sub(second, 1, 1))
	end
	local one = string.match(name, "^%s*(%S+)")
	if not one then
		return "?"
	end
	return string.upper(string.sub(one, 1, 2))
end

function M.estimate(e: number?): string?
	if type(e) ~= "number" then
		return nil
	end
	if e == math.floor(e) then
		return tostring(e)
	end
	return string.format("%.1f", e)
end

-- The board's pane title while it asks the window half to add a workspace: blocks cannot reach
-- the keychain or open prompts, so the window watches board titles for this one.
M.ADD_TITLE = "Linear · adding a workspace…"

-- The board's pane title while it asks the window half to start an omp chat on the issue in kv
-- `linear-todo.start`: only the window can open agents.
M.START_TITLE = "Linear · starting an omp chat…"

-- "Send to chat": the board asks the window half for the open chats (it answers with
-- `{act = "chats"}`), then to send kv `linear-todo.send` ({pane, label, prompt}) to one of them.
M.CHATS_TITLE = "Linear · listing chats…"
M.SEND_TITLE = "Linear · sending to a chat…"

-- The board asks the window half to focus the chat pane in kv `linear-todo.focus`.
M.FOCUS_TITLE = "Linear · focusing a chat…"

-- The board has a workspace but no API key (its block just started): the window half, which
-- checks board titles every second, hands the keys over.
M.KEY_TITLE = "Linear · connecting…"

-- Create modal ----------------------------------------------------------------

M.PRIORITIES = { { value = 0, label = "No priority" }, { value = 1, label = "Urgent" }, { value = 2, label = "High" }, { value = 3, label = "Medium" }, { value = 4, label = "Low" } }

local SCALES: { [string]: { number } } = {
	exponential = { 1, 2, 4, 8, 16, 32, 64 },
	fibonacci = { 1, 2, 3, 5, 8, 13, 21 },
	linear = { 1, 2, 3, 4, 5, 6, 7 },
	-- shortcut: T-shirt sizes are assumed to store Linear's fibonacci points; check against a T-shirt team if one appears.
	tShirt = { 1, 2, 3, 5, 8, 13, 21 },
}
local SIZES: { [number]: string } = { [1] = "XS", [2] = "S", [3] = "M", [5] = "L", [8] = "XL", [13] = "XXL", [21] = "XXXL" }

export type Estimation = { type: string?, allowZero: boolean, extended: boolean }

function M.estimateLabel(scale: string?, value: number): string
	if scale == "tShirt" and SIZES[value] then
		return SIZES[value]
	end
	return value .. (if value == 1 then " point" else " points")
end

-- The team's estimate choices, empty when it does not estimate ("notUsed").
function M.estimateOptions(est: Estimation?): { { value: number, label: string } }
	local scale = est and est.type and SCALES[est.type]
	if not est or not scale then
		return {}
	end
	local out = {}
	if est.allowZero then
		table.insert(out, { value = 0, label = M.estimateLabel(est.type, 0) })
	end
	for i = 1, if est.extended then 7 else 5 do
		table.insert(out, { value = scale[i], label = M.estimateLabel(est.type, scale[i]) })
	end
	return out
end

-- Case-insensitive substring match; an empty query matches everything.
function M.matches(text: string, query: string): boolean
	return query == "" or string.find(string.lower(text), string.lower(query), 1, true) ~= nil
end

-- ProseMirror node names arrive as `bullet_list` or `bulletList`.
local function kind(n: any): string
	return if type(n) == "table" and type(n.type) == "string" then string.lower((string.gsub(n.type, "_", ""))) else ""
end

local function children(n: any): { any }
	return if type(n.content) == "table" then n.content else {}
end

local function inline(n: any): string
	local k = kind(n)
	if k == "text" then
		local t = if type(n.text) == "string" then n.text else ""
		for _, mark in (if type(n.marks) == "table" then n.marks else {}) do
			local m = kind(mark)
			if m == "code" then
				t = "`" .. t .. "`"
			elseif m == "bold" or m == "strong" then
				t = "**" .. t .. "**"
			elseif m == "italic" or m == "em" then
				t = "_" .. t .. "_"
			elseif m == "strike" or m == "strikethrough" then
				t = "~~" .. t .. "~~"
			elseif m == "link" and type(mark.attrs) == "table" and type(mark.attrs.href) == "string" then
				t = "[" .. t .. "](" .. mark.attrs.href .. ")"
			end
		end
		return t
	elseif k == "hardbreak" then
		return "\n"
	end
	local parts = {}
	for _, c in children(n) do
		table.insert(parts, inline(c))
	end
	if #parts == 0 and type(n.attrs) == "table" and type(n.attrs.label) == "string" then
		return n.attrs.label
	end
	return table.concat(parts)
end

local block: (n: any) -> string

-- `lead` starts the item's first line; later lines are indented under it.
local function item(n: any, lead: string): string
	local parts = {}
	for _, c in children(n) do
		table.insert(parts, block(c))
	end
	local text = table.concat(parts, "\n")
	return lead .. (string.gsub(text, "\n", "\n" .. string.rep(" ", #lead)))
end

block = function(n: any): string
	local k = kind(n)
	local attrs = if type(n.attrs) == "table" then n.attrs else {}
	if k == "paragraph" then
		return inline(n)
	elseif k == "heading" then
		return string.rep("#", tonumber(attrs.level) or 1) .. " " .. inline(n)
	elseif k == "bulletlist" or k == "orderedlist" or k == "todolist" or k == "tasklist" then
		local lines = {}
		for i, it in children(n) do
			local ia = if type(it.attrs) == "table" then it.attrs else {}
			local lead = if k == "orderedlist" then i .. ". "
				elseif k == "bulletlist" then "- "
				else (if ia.done or ia.checked then "- [x] " else "- [ ] ")
			table.insert(lines, item(it, lead))
		end
		return table.concat(lines, "\n")
	elseif k == "codeblock" then
		return "```" .. (if type(attrs.language) == "string" then attrs.language else "") .. "\n" .. inline(n) .. "\n```"
	elseif k == "blockquote" then
		local inner = {}
		for _, c in children(n) do
			table.insert(inner, block(c))
		end
		return "> " .. (string.gsub(table.concat(inner, "\n\n"), "\n", "\n> "))
	elseif k == "horizontalrule" then
		return "---"
	elseif #children(n) > 0 and kind(children(n)[1]) ~= "text" then
		local inner = {}
		for _, c in children(n) do
			table.insert(inner, block(c))
		end
		return table.concat(inner, "\n\n")
	end
	return inline(n)
end

-- Markdown of a ProseMirror document (Linear's `descriptionData`); nil when it is not one.
function M.markdown(doc: any): string?
	if type(doc) ~= "table" or kind(doc) ~= "doc" then
		return nil
	end
	return block(doc)
end

-- The issue fields an issue template's `templateData` sets, read defensively. `descData`:
-- its `descriptionData` already decoded when Linear sent it as a JSON string.
function M.templateFields(data: any, descData: any?): { [string]: any }
	local out: { [string]: any } = {}
	if type(data) ~= "table" then
		return out
	end
	for _, f in { "title", "stateId", "assigneeId", "projectId", "cycleId", "dueDate" } do
		if type(data[f]) == "string" and data[f] ~= "" then
			out[f] = data[f]
		end
	end
	for _, f in { "priority", "estimate" } do
		if type(data[f]) == "number" then
			out[f] = data[f]
		end
	end
	if type(data.labelIds) == "table" then
		-- A copy: decoded JSON is read-only.
		local ids: { string } = {}
		for _, id in data.labelIds do
			table.insert(ids, id)
		end
		out.labelIds = ids
	end
	out.description = if type(data.description) == "string" then data.description else M.markdown(descData or data.descriptionData)
	return out
end

-- `t` plus `days`, as Linear's YYYY-MM-DD; `t` is a `*t` date table.
function M.addDays(t: any, days: number): string
	return os.date("%Y-%m-%d", os.time({ year = t.year, month = t.month, day = t.day + days, hour = 12 })) :: string
end

function M.isDate(s: string): boolean
	return string.match(s, "^%d%d%d%d%-%d%d%-%d%d$") ~= nil
end

function M.rewritePrompt(title: string, description: string, teamKey: string): string
	local desc = if string.match(description, "%S") then description else "(empty)"
	return "Rewrite the description of a Linear issue for team " .. teamKey .. ". Keep every fact, link, name and code snippet; invent nothing.\n"
		.. "Make it clear and well structured Markdown: a one-line summary, then short sections (## headings) or bullet lists where they help, and an acceptance checklist (- [ ]) when the text implies one.\n"
		.. "Reply with the new description only: no preamble, no title line, no closing remarks, not wrapped in a code fence.\n\n"
		.. "Title: " .. title .. "\n\nCurrent description:\n" .. desc
end

-- The model's reply as a description: trimmed, one wrapping code fence removed; nil when empty.
function M.cleanRewrite(out: string): string?
	local s = string.match(out, "^%s*(.-)%s*$") or ""
	local inner = string.match(s, "^```%w*\n(.-)\n```$")
	if inner and not string.find(inner, "\n```", 1, true) then
		s = string.match(inner, "^%s*(.-)%s*$") or ""
	end
	return if s == "" then nil else s
end

-- One issue of a multi-issue message; `description` nil means it could not be loaded. `blockers`: the
-- identifiers of open issues blocking it (Model.openBlockers), when its detail loaded.
export type StartEntry = { issue: any, title: string, stateName: string?, description: string?, blockers: { string }? }

-- The identifiers of the open issues that block an issue, from Linear.detail's `related` list.
function M.openBlockers(related: any): { string }
	local out: { string } = {}
	for _, r in (if type(related) == "table" then related else {}) do
		local other = if type(r) == "table" and r.inverse and r.type == "blocks" then r.issue else nil
		local st = if type(other) == "table" and type(other.state) == "table" then other.state.type else nil
		if other and st ~= "completed" and st ~= "canceled" and st ~= "duplicate" then
			table.insert(out, tostring(other.identifier))
		end
	end
	return out
end

-- The workflow closing every Start and Send to chat message: for one issue, or (2+ entries) one plan over all.
local function brief(entries: { StartEntry }): string
	local idents, fixes = {}, {}
	for _, e in entries do
		table.insert(idents, e.issue.identifier)
		table.insert(fixes, "Fixes " .. e.issue.identifier)
	end
	local one = #entries == 1
	local subs = {
		fetch = if one then "the issue" else "each issue",
		any = if one then "the issue" else "any issue",
		scope = if one then "this issue" else "these issues",
		plan = if one then "Write the plan." else "Write ONE plan covering all of them.",
		branch = if one then "Linear's gitBranchName" else "the first issue's Linear gitBranchName",
		prTitle = if one then idents[1] .. ": " .. entries[1].title else table.concat(idents, ", ") .. ": <short summary>",
		fixes = table.concat(fixes, ", "),
		planFile = ".plans/" .. idents[1] .. ".md",
		labelled = if one then "the issue has" else "every issue has",
	}
	return (string.gsub([==[
## Before you start

- Fetch {fetch} from Linear (get_issue, list_comments): comments, attachments, sub-issues, parent, blockers, gitBranchName; the text above may be stale. If {any} is Done or Canceled, stop and ask me. A blocker with an open PR: stack on it. Base your worktree and PR on its branch, name it in the PR body, take the next free migration and ADR numbers after every open PR, and never merge your PR. A blocker with no PR: stop and ask me.
- Scope: {scope} plus anything related; name every extra issue in the plan.
- Notes vault: if the repo's AGENTS.md names one, search it for context before asking me, and follow its folder rules.

## Hard stops: ask me and wait. Nothing else needs my input.

1. The plan reviewer answers ASK (see 1. Plan).
2. The look check, if the plan has one.
3. Before merge, the diff touches something the repo's AGENTS.md says I merge myself (without such a list: a migration, a dependency or platform file, auth, payments, RLS or security-definer SQL, a rule file, or more than 15 files or 500 lines): hand over (see 4. Handover) and stop. Never run `gh pr merge` on it.
4. You could not QA the changed behavior, or a reviewer asks for human QA. Say why.
5. Whenever the work grows much larger or riskier than planned.
6. Anything the repo's AGENTS.md says to ask me (such as a big feature's preview, or the first real email, SMS or payment).

## Unattended

Applies when {labelled} the `agent` label. Never ask and never wait. Where a hard stop or a plan question would ask me: stop work on the issue, comment the question on it in Linear, and end with `Needs you: <the question>`. Stop 3 is unchanged. Never settle a product rule (pricing, what earns or costs money, what a user sees or pays) that the issue's `## Decisions` doesn't. A safe default you chose goes in the PR under `## Defaults I chose`.

## 1. Plan

- Read the relevant code. Load skill://domain-modeling and keep to the repo's glossary and ADRs.
- The issue's `## Decisions` section, if it has one, is settled: plan on it and never ask about it again. Ask me (ask tool, at most 5 questions) only about product scope, hard-to-reverse choices, or where no safe default exists. Decide the rest yourself and list those decisions as defaults in the plan.
- Look check: yes when the deliverable is mainly how a page looks or feels. Then ask no taste questions; plan up to 3 variants.
- {plan} Write it to `{planFile}` (only that file; never PLAN.md). Implement nothing yet. If it adds a migration, put its SQL in the plan and the PR body. Apply it to the team's test database for QA, and to production only when I reply `apply` in the chat, before I merge. If the team has a `db` label, add it to the issue(s) now, so no other migration starts beside this one.
- Plan review: give one generic `task` subagent the issue text, the plan file path and the repo's AGENTS.md path. It reads only those and the code the plan names, and answers APPROVE, REVISE (numbered reasons) or ASK (one-line reason: the issue is too ambiguous to plan safely). It checks every acceptance criterion is covered, scope stays on the issue, AGENTS.md rules hold, the QA checklist has invalid input, wrong role, mobile and empty states, and no "default" is really a product decision. It also lists, one line each, what the `approval` check will stop for: a migration (with its SQL), a dependency, a platform file (build, hosting, CI or lint config), a sensitive path, more than 15 files.
- APPROVE: continue to Build. REVISE: fix the plan and review again, at most 2 rounds, then continue anyway and note the open points in the PR. ASK: stop 1. After approval write the domain-modeling docs (ADRs, glossary).

## 2. Build

- Move the issue(s) to In Progress; comment the plan (≤20 lines).
- Work only in a worktree, never the main checkout: `git fetch origin`, `git worktree add ../<repo>.<branch> -b {branch} origin/main` (`/` → `-` in the folder; reuse it if present; the blocker's branch instead of `origin/main` when you stack). Follow its AGENTS.md (it may be newer): setup, commands, QA accounts, previews.
- Implement through task subagents, in parallel where slices are independent: give each a precise slice and acceptance checks, and verify every result yourself. Keep edits in this chat to small fixes.
- Commit no scratch files (backups, screenshots, notes, .omp/).
- PR: title `{prTitle}`; body `## Summary`, `{fixes}`, `## Needs your merge` (only when the plan review listed such items; its lines), `## Risk` (what could break, and which sensitive areas it touches), `## How to revert` (revert the merge commit; say if a migration has to be undone by hand), `## Review`, `## Testing`. Look check: open a draft once the visible part works, open its Vercel preview in my default browser (not your browser tool) and ask me with the pages, states and variant links (`?v=a`, `?v=b`, `?v=c`). Fix my Vercel comments (see AGENTS.md) on this PR, resolve each thread, ask again. After I pick, delete the other variants and mark it ready.

## 3. Ship

- Comment the PR link on the issue(s); move them to In Review (list_issue_statuses if it is named differently).
- Review sized by risk. A diff that only touches docs, text in existing strings or tests gets no reviewer and no QA subagent: `ci` and `e2e` are enough, and `## Review` says so. Otherwise give each reviewer only the PR diff (`gh pr diff`), the plan and the repo's REVIEW.md if it has one, and have it read just the files the diff touches. Small diff (≤5 files, ≤200 lines): one `reviewer`; otherwise two in parallel (correctness; edge cases and UX). Add one `security-reviewer` when the diff touches a migration or a path AGENTS.md lists as sensitive (without such a list: auth, data access, RLS or SQL). Every reviewer also flags, with evidence: deviations from the plan or scope creep; bugs in what was built or claimed done; AGENTS.md violations; QA rows without evidence. Verify each finding and fix the real ones. List every finding in the PR's `## Review`: fixed, or dismissed with a one-line reason. One round; re-review only to confirm fixes of blocking findings.
- Delegate QA: turn the acceptance criteria into a numbered checklist (step, expected result) and give it, with the worktree path, port and QA accounts, to one `sonic` subagent. It returns only a table: # | step | expected | PASS/FAIL | one-line evidence. Don't run QA commands or read their output yourself. After fixes, send back only the failed rows. Put the final table in the PR's `## Testing`.
- Merge (merge commit) once `gh pr checks --watch` is green, unless stop 3 or 4 applies or you stacked.
- After merge: if AGENTS.md names a QA owner, post its human-QA comment on the issue(s), checking only what CI and your QA table can't prove (looks, copy, feel, judgement calls); @-mention and assign them, leave the issue(s) In Review and keep your QA accounts. Then remove the worktree once it is clean.

## 4. Handover

Before your final message, write or update the vault chat note AGENTS.md describes, if any: decisions, changes with the PR link, open items. Report what changed, the PR link, the QA table and unfixed findings. End your final message with one line: what still needs me, or "Nothing needs you." Stopped for my merge: that line is exactly `Needs you: merge <PR url> (<one-line reason>)`.]==], "{(%w+)}", subs))
end

-- URL, State, Priority, Assignee and Labels of `issue`, one "- " line each; unset ones are left out.
local function startFacts(issue: any, stateName: string?): string
	local lines = { "- URL: " .. tostring(issue.url) }
	if stateName then
		table.insert(lines, "- State: " .. stateName)
	end
	for _, p in M.PRIORITIES do
		if p.value == issue.priority and p.value ~= 0 then
			table.insert(lines, "- Priority: " .. p.label)
		end
	end
	local a = issue.assignee
	if type(a) == "table" and a.name then
		table.insert(lines, "- Assignee: " .. a.name)
	end
	local labels = {}
	for _, l in (if type(issue.labels) == "table" and type(issue.labels.nodes) == "table" then issue.labels.nodes else {}) do
		table.insert(labels, l.name)
	end
	if #labels > 0 then
		table.insert(lines, "- Labels: " .. table.concat(labels, ", "))
	end
	return table.concat(lines, "\n") .. "\n"
end

local function startDescription(description: string?): string
	return if description == nil
		then "(the description could not be loaded; read it in Linear)"
		elseif string.match(description, "%S") then description
		else "(no description)"
end

-- One issue's facts and description: the body of a single-issue message (the lead line names it).
local function issueBody(issue: any, stateName: string?, description: string?): string
	return startFacts(issue, stateName) .. "\n## Description\n\n" .. startDescription(description)
end

-- The first message of an omp chat started on `issue`; `description` nil means it could not be loaded.
function M.startPrompt(issue: any, title: string, stateName: string?, description: string?): string
	return "Start working on Linear issue " .. issue.identifier .. ": " .. title .. ".\n\n"
		.. issueBody(issue, stateName, description) .. "\n\n"
		.. brief({ { issue = issue, title = title, stateName = stateName, description = description } })
end

-- "TES-4, TES-11" and one "## TES-4: title" section per entry, each ending in a blank line.
local function sections(entries: { StartEntry }): (string, string)
	local idents, parts = {}, {}
	for _, e in entries do
		table.insert(idents, e.issue.identifier)
		table.insert(parts, "## " .. e.issue.identifier .. ": " .. e.title .. "\n\n"
			.. startFacts(e.issue, e.stateName) .. "\n"
			.. "### Description\n\n" .. startDescription(e.description) .. "\n\n")
	end
	return table.concat(idents, ", "), table.concat(parts)
end

-- `auto`: auto-start opened it, so it must not take the view.
export type StartItem = { prompt: string, issueId: string, model: string?, thinking: string?, cwd: string?, auto: boolean? }

-- The omp chats Start opens on `entries`: one chat per issue, in their order, with `opts`' picks.
function M.startPrompts(entries: { StartEntry }, opts: { model: string?, thinking: string?, cwd: string? }?): { StartItem }
	local o: { model: string?, thinking: string?, cwd: string? } = opts or {}
	local items: { StartItem } = {}
	for _, e in entries do
		table.insert(items, {
			prompt = M.startPrompt(e.issue, e.title, e.stateName, e.description),
			issueId = e.issue.id,
			model = o.model,
			thinking = o.thinking,
			cwd = o.cwd,
		})
	end
	return items
end

-- "Send to chat": `entries` handed to an open chat, with the same workflow as Start.
function M.contextPrompt(entries: { StartEntry }): string
	if #entries == 1 then
		local e = entries[1]
		return "Here is Linear issue " .. e.issue.identifier .. ": " .. e.title .. ".\n\n"
			.. issueBody(e.issue, e.stateName, e.description) .. "\n\n"
			.. brief(entries)
	end
	local idents, parts = sections(entries)
	return "Here are " .. #entries .. " Linear issues: " .. idents .. ".\n\n" .. parts .. brief(entries)
end

-- Agents with their own tile icon in Tern's tab list; others get the generic agent tile.
local AGENT_TILES = { omp = true, claude = true, codex = true, hermes = true }

-- A "Send to chat" target as Tern's tab list shows it: the tab's name, else the pane title (the
-- program's name, e.g. "omp", when the chat is untitled), else the cwd's last folder; `meta` is that
-- folder, the model (without its provider) and the agent's state; `icon` the program's tile icon.
function M.chatRow(tabName: string?, title: string, cwd: string, command: string?, model: string?, agentState: string): { label: string, meta: string, icon: string }
	local program = string.match(command or "", "^%s*\"?([^\"%s]+)") or ""
	program = string.lower((string.gsub(string.match(program, "[^/\\]+$") or "", "%.exe$", "")))
	local dir = (string.gsub(cwd, "[/\\]+$", ""))
	dir = string.match(dir, "[^/\\]+$") or cwd
	local label = if tabName and tabName ~= "" then tabName elseif title ~= "" then title elseif program ~= "" then program else dir
	local parts = if dir ~= "" then { dir } else {}
	if model and model ~= "" then
		table.insert(parts, string.match(model, "[^/]+$") or model)
	end
	table.insert(parts, (string.gsub(agentState, "_input$", "")))
	return { label = label, meta = table.concat(parts, " · "), icon = if AGENT_TILES[program] then "tile-" .. program else "tile-agent" }
end

-- Issue view ------------------------------------------------------------------

-- Seconds since the epoch of Linear's "2026-10-22T08:15:00.000Z" (UTC); nil when not one.
function M.epoch(iso: any): number?
	if type(iso) ~= "string" then
		return nil
	end
	local y, mo, d, h, mi, s = string.match(iso, "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
	if not y then
		return nil
	end
	-- Days from the civil date (Howard Hinnant's algorithm), so the local time zone never enters.
	local yy, m = tonumber(y) :: number, tonumber(mo) :: number
	if m <= 2 then
		yy -= 1
	end
	local era = yy // 400
	local yoe = yy - era * 400
	local doy = (153 * ((m + 9) % 12) + 2) // 5 + (tonumber(d) :: number) - 1
	local days = era * 146097 + yoe * 365 + yoe // 4 - yoe // 100 + doy - 719468
	return days * 86400 + (tonumber(h) :: number) * 3600 + (tonumber(mi) :: number) * 60 + (tonumber(s) :: number)
end

local AGO_UNITS: { { secs: number, suffix: string } } = {
	{ secs = 365 * 86400, suffix = "y" },
	{ secs = 30 * 86400, suffix = "mo" },
	{ secs = 86400, suffix = "d" },
	{ secs = 3600, suffix = "h" },
	{ secs = 60, suffix = "m" },
}

-- Linear's activity times: "just now", "5m ago", "2h ago", "3d ago", "4mo ago", "2y ago"; "" when
-- `iso` is not a time. `now` is seconds since the epoch.
function M.ago(iso: any, now: number): string
	local t = M.epoch(iso)
	if not t then
		return ""
	end
	local s = math.max(now - t, 0)
	for _, unit in AGO_UNITS do
		if s >= unit.secs then
			return math.floor(s / unit.secs) .. unit.suffix .. " ago"
		end
	end
	return "just now"
end

-- A relation change in Linear's history: `type` is "a" (added) or "r" (removed), then the
-- relation's letter. "ar" (added related) is confirmed against Linear; the other letters follow
-- the same pattern unconfirmed, and an unknown one still says added/removed.
local RELATION_NAMES: { [string]: string } = { r = "related issue", b = "blocking issue", d = "duplicate", s = "similar issue" }

function M.relationVerb(code: any): string
	local op, rel = string.match(if type(code) == "string" then code else "", "^([ar])(%a)$")
	if not op then
		return "changed a relation with"
	end
	return (if op == "a" then "added " else "removed ") .. (RELATION_NAMES[rel :: string] or "a relation with")
end

-- One line of the issue view's activity: `who` did `text` at `at` (Linear's ISO time); a State
-- change carries the new State's type, a relation change the other issue, a comment itself.
export type Entry = { at: string, kind: "created" | "state" | "relation" | "comment", who: string, text: string, stateType: string?, ident: string?, title: string?, comment: any? }

local function listOf(v: any): { any }
	return if type(v) == "table" then v else {}
end

local function nameOf(user: any, bot: any, fallback: string): string
	if type(user) == "table" and type(user.name) == "string" then
		return user.name
	elseif type(bot) == "table" and type(bot.name) == "string" then
		return bot.name
	end
	return fallback
end

-- The activity of `info` (Linear.detail's answer) oldest first: the creation, State changes,
-- relation changes and comments; equal times keep that order. Malformed entries are skipped.
function M.timeline(info: any): { Entry }
	local out: { Entry } = {}
	if type(info.createdAt) == "string" then
		table.insert(out, { at = info.createdAt, kind = "created", who = nameOf(info.creator, nil, "Someone"), text = "created the issue" })
	end
	local titles: { [string]: string } = {}
	for _, r in listOf(info.related) do
		local other = r.issue
		if type(other) == "table" and type(other.identifier) == "string" and type(other.title) == "string" then
			titles[other.identifier] = other.title
		end
	end
	for _, h in listOf(info.history) do
		if type(h) ~= "table" or type(h.createdAt) ~= "string" then
			continue
		end
		local who = nameOf(h.actor, h.botActor, "Linear")
		local from, to = h.fromState, h.toState
		if type(from) == "table" and type(to) == "table" and type(from.name) == "string" and type(to.name) == "string" then
			table.insert(out, { at = h.createdAt, kind = "state", who = who, text = "moved from " .. from.name .. " to " .. to.name, stateType = if type(to.type) == "string" then to.type else nil })
		end
		for _, rc in listOf(h.relationChanges) do
			if type(rc) == "table" and type(rc.identifier) == "string" then
				table.insert(out, { at = h.createdAt, kind = "relation", who = who, text = M.relationVerb(rc.type), ident = rc.identifier, title = titles[rc.identifier] })
			end
		end
	end
	for _, c in listOf(info.comments) do
		if type(c) == "table" and type(c.createdAt) == "string" then
			table.insert(out, { at = c.createdAt, kind = "comment", who = nameOf(c.user, c.botActor, "Linear"), text = "", comment = c })
		end
	end
	local order: { [Entry]: number } = {}
	for i, e in out do
		order[e] = i
	end
	table.sort(out, function(a: Entry, b: Entry): boolean
		if a.at ~= b.at then
			return a.at < b.at
		end
		return order[a] < order[b]
	end)
	return out
end

-- Tasks View --------------------------------------------------------------------

-- omp --thinking values
M.THINKING = { "off", "minimal", "low", "medium", "high", "xhigh", "max", "auto" }
local DEFAULT_LEVELS = { "minimal", "low", "medium", "high", "xhigh", "max" }

export type TaskGroups = { open: { any }, backlog: { any }, done: { any } }

-- `cols` from M.columns: open = started then unstarted issues; backlog and completed apart.
function M.taskGroups(cols: { Column }): TaskGroups
	local g: TaskGroups = { open = {}, backlog = {}, done = {} }
	local function add(into: { any }, stype: string)
		for _, col in cols do
			if col.state.type == stype then
				table.move(col.issues, 1, #col.issues, #into + 1, into)
			end
		end
	end
	add(g.open, "started")
	add(g.open, "unstarted")
	add(g.backlog, "backlog")
	add(g.done, "completed")
	return g
end

-- Linked chats ------------------------------------------------------------------

local AGENT_KINDS = { working = "running", waiting_input = "needs", exited = "stopped" }

-- A linked chat's kind from Tern's agent state. An idle chat is "failed" when its last turn failed,
-- "review" until you have looked at it (`unseen`), then "idle".
function M.agentKind(state: any, unseen: boolean?, failed: boolean?): string?
	if state == "idle" then
		return if failed then "failed" elseif unseen then "review" else "idle"
	end
	return if type(state) == "string" then AGENT_KINDS[state] else nil
end

-- The chat kinds, most urgent first, as the header's chips order them ("blocked" is the CI watch's).
M.CHAT_KINDS = { "needs", "blocked", "failed", "review", "running", "idle", "stopped" }

local CHAT_LABELS: { [string]: string } = {
	needs = "Needs you",
	blocked = "Blocked",
	failed = "Failed",
	review = "Ready for you",
	running = "Working",
	idle = "Idle",
	stopped = "Stopped",
}

function M.chatLabel(kind: string?): string?
	return CHAT_LABELS[kind or ""]
end

-- kv `chats` rows, for programs outside Tern (docs/sync-model.md): the window half's chat rows that
-- have a pane, by pane, each with the kind the board shows (`ci`: kv `ci`) and its pane's title.
export type ChatRow = { pane: number, kind: string, title: string?, cwd: string?, issue: string?, ident: string? }
function M.chatExport(rows: { any }, ci: { [string]: any }?, titles: { [number]: string }): { ChatRow }
	local out: { ChatRow } = {}
	for _, r in rows do
		if r.pane then
			local held = r.issue and ci and ci[r.issue]
			table.insert(out, {
				pane = r.pane,
				kind = if held and held.blocked then "blocked" else M.agentKind(r.state, r.unseen, r.failed) or "stopped",
				title = titles[r.pane],
				cwd = r.cwd,
				issue = r.issue,
				ident = r.ident,
			})
		end
	end
	table.sort(out, function(a, b)
		if a.pane ~= b.pane then
			return a.pane < b.pane
		end
		return (a.issue or a.ident or "") < (b.issue or b.ident or "")
	end)
	return out
end

-- `title` when it is a chat's own name, which omp starts with an icon (a private-use character); nil
-- for any other pane title, such as the command the chat is running.
function M.chatName(title: string?): string?
	local ok, cp = pcall(utf8.codepoint, title or "", 1)
	if ok and type(cp) == "number" and ((cp >= 0xE000 and cp <= 0xF8FF) or cp >= 0xF0000) then
		return title
	end
	return nil
end

-- `resume`: the chat is closed and its omp session can be opened again. A blocked Issue's line is
-- M.blockedLine's.
function M.agentLine(kind: string?, seconds: number?, resume: boolean?): string?
	if kind == "running" then
		if not seconds or seconds < 60 then
			return "Working"
		end
		local m = seconds // 60
		return if m < 60 then "Working · " .. m .. "m" else "Working · " .. m // 60 .. "h " .. m % 60 .. "m"
	elseif kind == "stopped" and resume then
		return "Stopped · Resume"
	elseif kind == "blocked" then
		return nil
	end
	return CHAT_LABELS[kind or ""]
end

-- The board forgets the window half's chat states when no push came for this long (seconds; the
-- window pushes at least every 4 s), and a link whose pane has been missing this long is closed.
M.AGENTS_TTL = 15
M.LINK_GRACE = 30

-- An Issue identifier ("FIX-111") standing on its own.
local IDENT = "%f[%w](%u[%u%d]*%-%d+)%f[%W]"

-- The Issue identifiers a chat is about, to link chats the board did not start: the first one in the
-- tab's name, else in the pane title, else from the chat's first message: every issue of a board Start
-- or Send to chat message, else the first identifier on its first line. The board drops those that
-- are not its issues ("UTF-8").
function M.chatIdents(tabName: string?, title: string?, first: string?): { string }
	for _, name in { tabName or "", title or "" } do
		local id = string.match(name, IDENT)
		if id then
			return { id }
		end
	end
	local out: { string } = {}
	if type(first) ~= "string" then
		return out
	end
	local one = string.match(first, "^Start working on Linear issue (%u[%u%d]*%-%d+):") or string.match(first, "^Here is Linear issue (%u[%u%d]*%-%d+):")
	if one then
		return { one }
	end
	local many = string.match(first, "^Here are %d+ Linear issues: ([^\n]-)%.\n")
	if many then
		for id in string.gmatch(many, IDENT) do
			if not table.find(out, id) then
				table.insert(out, id)
			end
		end
		return out
	end
	local id = string.match(string.match(first, "^[^\n]*") or "", IDENT)
	return if id then { id } else out
end

local URGENCY: { [string]: number } = { needs = 1, failed = 2, review = 3, running = 4, idle = 5, stopped = 6 }

-- The chat an Issue shows out of `rows` (the window half's rows for it: {pane?, state, unseen?,
-- failed?, adopted?, ended?}), and the kinds of its other open chats: the most urgent one, so a chat
-- that needs you is never hidden behind an idle one; among equals the chat the board started or sent
-- the Issue to, then the newest pane. Closed chats (no pane) count only when none is open: then the
-- one closed last.
function M.chatPick(rows: { any }): (any, { string })
	local open: { any } = {}
	for _, r in rows do
		if r.pane ~= nil then
			table.insert(open, r)
		end
	end
	if #open == 0 then
		local last: any = nil
		for _, r in rows do
			if last == nil or (r.ended or 0) > (last.ended or 0) then
				last = r
			end
		end
		return last, {}
	end
	local function kind(r: any): string
		return M.agentKind(r.state, r.unseen, r.failed) or "stopped"
	end
	table.sort(open, function(a: any, b: any): boolean
		local ra, rb = URGENCY[kind(a)], URGENCY[kind(b)]
		if ra ~= rb then
			return ra < rb
		end
		if (a.adopted == true) ~= (b.adopted == true) then
			return not a.adopted
		end
		return a.pane > b.pane
	end)
	local also: { string } = {}
	for i = 2, #open do
		table.insert(also, kind(open[i]))
	end
	return open[1], also
end

-- How many of `issues` have a chat of each kind; `kinds`: Issue id → chat kind.
function M.chatCounts(kinds: { [string]: string }, issues: { any }): { [string]: number }
	local out: { [string]: number } = {}
	for _, issue in issues do
		local k = kinds[issue.id]
		if k then
			out[k] = (out[k] or 0) + 1
		end
	end
	return out
end

-- A link's pane is gone for good: its pane closed, or this window saw it alive and has missed it
-- for LINK_GRACE seconds. A pane this window never saw (another window's) is never gone.
function M.linkGone(seen: boolean, missingFor: number?, closed: boolean): boolean
	return closed or (seen and missingFor ~= nil and missingFor >= M.LINK_GRACE)
end

-- The omp session id (a UUID) in the session file path `tern inspect` reports for a pane.
function M.sessionId(path: any): string?
	if type(path) ~= "string" then
		return nil
	end
	local x = "%x%x%x%x"
	return (string.match(path, "_(" .. x .. x .. "%-" .. x .. "%-" .. x .. "%-" .. x .. "%-" .. x .. x .. x .. ")%.jsonl$"))
end

-- `idents` without the Issues its chat was unlinked from (`off`: identifier → true).
function M.identsLeft(idents: { string }, off: { [string]: any }?): { string }
	if not off then
		return idents
	end
	local out: { string } = {}
	for _, ident in idents do
		if not off[ident] then
			table.insert(out, ident)
		end
	end
	return out
end

-- What a link does with the session its pane runs now (`current`, nil when unknown): "keep" it,
-- "update" to it, or "closed" when the first look after a window load finds another chat in the
-- pane (the pane id went to a different chat over a restart).
function M.linkCheck(stored: string?, current: string?, first: boolean): string
	if current == nil or stored == current then
		return "keep"
	elseif stored ~= nil and first then
		return "closed"
	end
	return "update"
end

-- The Tern session a Linear workspace's chats open in: the first of `sessions` ({id, name}) named
-- like the workspace, its name's first word, its URL key or the team key, ignoring case, spaces and
-- punctuation. Nil when none is.
function M.sessionFor(sessions: { any }, orgName: string?, urlKey: string?, teamKey: string?): number?
	local function norm(s: any): string
		return if type(s) == "string" then (string.gsub(string.lower(s), "[^%w]", "")) else ""
	end
	local want: { [string]: boolean } = {}
	for _, s in { norm(orgName), norm(string.match(orgName or "", "^%s*(%S+)")), norm(urlKey), norm(teamKey) } do
		if s ~= "" then
			want[s] = true
		end
	end
	for _, s in sessions do
		if type(s) == "table" and want[norm(s.name)] then
			return s.id
		end
	end
	return nil
end

-- Short age of a Linear ISO time; "" when not a time.
function M.short(iso: any, now: number): string
	local t = M.epoch(iso)
	if not t then
		return ""
	end
	local s = now - t
	if s < 60 then
		return "now"
	elseif s < 3600 then
		return s // 60 .. "m"
	elseif s < 86400 then
		return s // 3600 .. "h"
	end
	local d = s // 86400
	if d < 7 then
		return d .. "d"
	elseif d < 30 then
		return d // 7 .. "w"
	elseif d < 365 then
		return d // 30 .. "mo"
	end
	return d // 365 .. "y"
end

-- Thinking pill cycle: nil → "off" → "auto" → each level → nil; unknown restarts at "off".
function M.nextThinking(current: string?, levels: { string }?): string?
	if current == nil then
		return "off"
	end
	local cycle = { "off", "auto" }
	local src = if levels and #levels > 0 then levels else DEFAULT_LEVELS
	table.move(src, 1, #src, 3, cycle)
	local i = table.find(cycle, current)
	return if i then cycle[i + 1] else "off"
end

function M.safeArg(s: any): boolean
	return type(s) == "string" and #s >= 1 and #s <= 200 and string.find(s, "^[%w%._/:%-]+$") ~= nil
end

-- No advisor and no plan mode: a reviewer subagent approves the plan (see the brief), you merge risky PRs
-- yourself, and the pre-merge reviewers do what the advisor used to.
function M.startCommand(dir: string, model: string?, thinking: string?): string
	local cmd = 'omp --config "' .. dir .. '/plan-mode.yml"'
	if M.safeArg(model) then
		cmd ..= " --model " .. (model :: string)
	end
	if thinking and table.find(M.THINKING, thinking) then
		cmd ..= " --thinking " .. thinking
	end
	return cmd
end

-- Opens omp session `session` again, with the board's overlay when Start had opened the chat
-- (`started`). Nil when the id is not safe on a command line.
function M.resumeCommand(dir: string, session: any, started: boolean?): string?
	if not M.safeArg(session) then
		return nil
	end
	return (if started then 'omp --config "' .. dir .. '/plan-mode.yml"' else "omp") .. " --resume " .. session
end

-- Auto-start --------------------------------------------------------------------

M.AUTO_LABEL = "agent"
-- Labels that make a lane: `db`, and every label that starts with `area:` (case-insensitive).
M.DB_LABEL = "db"
M.AREA_PREFIX = "area:"
M.AUTO_MAX = 3
M.AUTO_DEFAULT_MAX = 2
M.BUDGET_LIMIT = 0.8
M.CI_ROUNDS = 2

export type AutoSettings = { on: boolean, max: number }

-- kv `linear-todo.auto`; malformed fields fall back one by one to off and AUTO_DEFAULT_MAX.
function M.autoSettings(raw: any): AutoSettings
	local t = if type(raw) == "table" then raw else {}
	local max = M.AUTO_DEFAULT_MAX
	-- `m == m` drops NaN.
	local m = t.max
	if type(m) == "number" and m == m then
		max = math.clamp(math.floor(m), 1, M.AUTO_MAX)
	end
	return { on = t.on == true, max = max }
end

function M.hasLabel(issue: any, name: string): boolean
	local l = issue.labels
	local want = string.lower(name)
	for _, n in (if type(l) == "table" and type(l.nodes) == "table" then l.nodes else {}) do
		if type(n) == "table" and type(n.name) == "string" and string.lower(n.name) == want then
			return true
		end
	end
	return false
end

-- `linked`: Issue id → its linked chat's agent state; every chat not exited holds a slot (the host
-- leaves out chats whose PR is merged or closed).
function M.busySlots(linked: { [string]: string }): number
	local n = 0
	for _, s in linked do
		if s ~= "exited" then
			n += 1
		end
	end
	return n
end

-- The lanes `issue` runs in (lower case): its `db` label and its `area:` labels.
function M.lanes(issue: any): { string }
	local out: { string } = {}
	local l = issue.labels
	for _, n in (if type(l) == "table" and type(l.nodes) == "table" then l.nodes else {}) do
		local name = if type(n) == "table" and type(n.name) == "string" then string.lower(n.name) else ""
		if name == M.DB_LABEL or (#name > #M.AREA_PREFIX and string.sub(name, 1, #M.AREA_PREFIX) == M.AREA_PREFIX) then
			table.insert(out, name)
		end
	end
	return out
end

-- Opted-in Issues that may auto-start now, in List order (M.list). `skipped`: Issue id → the
-- `updatedAt` it had when it was found not ready (it waits until the Issue changes), or any other
-- value while it waits on a blocker (the host drops that entry when the wait is over). An Issue whose
-- lane is held by an Issue with an open chat, or by an earlier candidate, waits too.
function M.autoCandidates(cols: { Column }, viewerId: string?, started: { [string]: any }, linked: { [string]: string }, skipped: { [string]: any }): { any }
	local out: { any } = {}
	if viewerId == nil then
		return out
	end
	local held: { [string]: boolean } = {}
	for _, col in cols do
		for _, issue in col.issues do
			local chat = linked[issue.id]
			if chat ~= nil and chat ~= "exited" then
				for _, lane in M.lanes(issue) do
					held[lane] = true
				end
			end
		end
	end
	for _, col in cols do
		if col.state.type ~= "unstarted" then
			continue
		end
		for _, issue in (M.nest(col.issues)) do
			local a = issue.assignee
			local chat = linked[issue.id]
			if type(a) == "table" and a.id == viewerId and M.hasLabel(issue, M.AUTO_LABEL)
				and started[issue.id] == nil and (chat == nil or chat == "exited")
				and (skipped[issue.id] == nil or (type(skipped[issue.id]) == "string" and skipped[issue.id] ~= issue.updatedAt)) then
				local lanes = M.lanes(issue)
				local free = true
				for _, lane in lanes do
					free = free and not held[lane]
				end
				if free then
					for _, lane in lanes do
						held[lane] = true
					end
					table.insert(out, issue)
				end
			end
		end
	end
	return out
end

-- Why `description` isn't ready for an unattended chat, or nil when it is. Ready means an acceptance
-- checklist (`- [ ]` items) and no open question: no "TBD", no line outside the checklist that
-- starts with Confirm, Fill in or Decide, and no line ending in ": not asked" (a product rule its
-- owner has not confirmed, as the ticket drafter writes it).
function M.notReady(description: string): string?
	local checklist = false
	for line in string.gmatch(description .. "\n", "([^\n]*)\n") do
		local item = string.match(line, "^%s*[-*+]%s+%[[ xX]%]%s+%S")
		checklist = checklist or item ~= nil
		local text = string.match((string.gsub(line, "^[%s%-%*%+>#%d%.%)]*", "")), "^(.-)%s*$") or ""
		local lower = string.lower(text)
		if string.find(line, "%f[%w]TBD%f[%W]") or string.find(lower, ":%s*not asked%.?$")
			or (item == nil and (string.find(lower, "^confirm%f[%W]") or string.find(lower, "^fill in%f[%W]") or string.find(lower, "^decide%f[%W]"))) then
			return "open question: " .. (if #text > 60 then string.sub(text, 1, 57) .. "…" else text)
		end
	end
	return if checklist then nil else "no acceptance checklist (- [ ] items)"
end

export type Budget = { blocked: boolean, reason: string?, used: number? }

local BUDGET_WINDOWS: { [string]: string } = { ["anthropic:5h"] = "Claude 5-hour window", ["anthropic:7d"] = "Claude 7-day window" }

-- `omp usage --json -p anthropic`: the highest of the 5-hour and 7-day fractions against `limit`.
function M.budget(stdout: string?, limit: number): Budget
	local ok, data = pcall(tern.json.decode, stdout or "")
	local used: number?, window: string? = nil, nil
	for _, r in listOf(if ok and type(data) == "table" then data.reports else nil) do
		for _, l in listOf(if type(r) == "table" then r.limits else nil) do
			local name = if type(l) == "table" then BUDGET_WINDOWS[l.id] else nil
			local a = if name then l.amount else nil
			if type(a) ~= "table" then
				continue
			end
			local f: number? = nil
			if type(a.usedFraction) == "number" then
				f = a.usedFraction
			elseif type(a.used) == "number" and type(a.limit) == "number" and a.limit > 0 then
				f = a.used / a.limit
			end
			if f and f == f and (used == nil or f > used) then
				used, window = f, name
			end
		end
	end
	if used == nil then
		return { blocked = true, reason = "usage unknown" }
	elseif used >= limit then
		-- The epsilon keeps 0.29 at 29%, not 28%.
		return { blocked = true, used = used, reason = (window :: string) .. " at " .. math.floor(used * 100 + 1e-9) .. "%" }
	end
	return { blocked = false, used = used }
end

-- CI watch ----------------------------------------------------------------------

export type Pr = { number: number, url: string, state: string, sha: string, ci: string, failed: { string }, gated: { string }, runId: string?, draft: boolean? }

-- Checks only a person can pass (an approval, not a code fix). A run GitHub holds for approval (ACTION_REQUIRED)
-- counts too.
M.HUMAN_CHECKS = { ["platform-guard"] = true }

local RED_RUN = { FAILURE = true, TIMED_OUT = true, CANCELLED = true, ACTION_REQUIRED = true, STARTUP_FAILURE = true }

local function str(v: any): string
	return if type(v) == "string" then v else ""
end

-- `gh pr view <branch> --json number,url,state,headRefOid,statusCheckRollup,isDraft`; nil when not a PR.
-- `ci` is pending, red (a check the chat can fix failed), gated (only human checks failed), green or none.
function M.prStatus(stdout: string?): Pr?
	local ok, data = pcall(tern.json.decode, stdout or "")
	if not ok or type(data) ~= "table" or type(data.number) ~= "number" then
		return nil
	end
	local rollup = listOf(data.statusCheckRollup)
	local pending, red = false, false
	local failed: { string }, gated: { string } = {}, {}
	local runId: string? = nil
	for _, c in rollup do
		if type(c) ~= "table" then
			continue
		end
		local bad, name, run = false, "", nil
		if c.__typename == "StatusContext" then
			local s = str(c.state)
			pending = pending or s == "PENDING" or s == "EXPECTED"
			bad, name = s == "FAILURE" or s == "ERROR", str(c.context)
		elseif c.status ~= "COMPLETED" then
			pending = true
		else
			bad, name = RED_RUN[str(c.conclusion)] == true, str(c.name)
			run = string.match(str(c.detailsUrl), "/actions/runs/(%d+)")
		end
		if bad then
			local human = M.HUMAN_CHECKS[name] == true or str(c.conclusion) == "ACTION_REQUIRED"
			local list = if human then gated else failed
			if not table.find(list, name) then
				table.insert(list, name)
			end
			if not human then
				red = true
				runId = runId or run
			end
		end
	end
	local ci = if pending then "pending" elseif red then "red" elseif #gated > 0 then "gated" elseif #rollup > 0 then "green" else "none"
	return { number = data.number, url = str(data.url), state = str(data.state), sha = str(data.headRefOid), ci = ci, failed = failed, gated = gated, runId = runId, draft = data.isDraft == true }
end

-- An open PR the next Issue of a chain may build on: not a draft, and no check pending or red.
function M.stackable(pr: Pr?): boolean
	return pr ~= nil and pr.state == "OPEN" and not pr.draft and pr.ci ~= "pending" and pr.ci ~= "red"
end

-- `sha`: the commit the last CI message went out for; `gate`: the commit last blocked on human checks.
export type CiEntry = { rounds: number, sha: string?, gate: string?, blocked: string? }
export type CiStep = { action: string, entry: CiEntry?, reason: string? }

-- What the CI watch does with one linked Issue's PR; `entry` is the record to store (nil deletes it).
-- Failed human checks block the Issue at once and never go to the chat.
function M.ciStep(entry: CiEntry?, pr: Pr?, agentState: string?, maxRounds: number): CiStep
	if pr == nil then
		return { action = "none", entry = entry }
	elseif pr.state == "MERGED" or pr.state == "CLOSED" or pr.ci == "green" then
		return { action = if entry ~= nil then "clear" else "none", entry = nil }
	elseif agentState == "working" or agentState == "waiting_input" then
		return { action = "none", entry = entry }
	elseif pr.ci == "gated" then
		local reason = "needs you: " .. table.concat(pr.gated, ", ") .. " on #" .. pr.number
		if entry and entry.gate == pr.sha and entry.blocked == reason then
			return { action = "none", entry = entry }
		end
		local e: CiEntry = { rounds = if entry then entry.rounds or 0 else 0, sha = entry and entry.sha, gate = pr.sha, blocked = reason }
		return { action = "block", reason = reason, entry = e }
	elseif pr.ci ~= "red" or (entry and entry.sha == pr.sha) then
		return { action = "none", entry = entry }
	end
	local rounds = if entry then entry.rounds or 0 else 0
	if agentState == nil or agentState == "exited" then
		local reason = "chat closed with red CI"
		return { action = "block", reason = reason, entry = { rounds = rounds, sha = pr.sha, blocked = reason } }
	elseif rounds < maxRounds then
		return { action = "send", entry = { rounds = rounds + 1, sha = pr.sha } }
	end
	local reason = "CI red after " .. maxRounds .. " rounds"
	return { action = "block", reason = reason, entry = { rounds = rounds, sha = pr.sha, blocked = reason } }
end

-- The message sent to an idle chat whose PR went red.
function M.ciPrompt(identifier: string, pr: Pr, round: number, maxRounds: number): string
	local checks = if #pr.failed > 0 then ": " .. table.concat(pr.failed, ", ") else ""
	local how = if pr.runId then "gh run view " .. pr.runId .. " --log-failed" else "gh pr checks " .. pr.number
	return "PR #" .. pr.number .. " for " .. identifier .. " has failing checks" .. checks
		.. " (round " .. round .. " of " .. maxRounds .. ").\n\n"
		.. "Run `" .. how .. "` to see why, fix it in the same worktree, push, and wait for the checks. The hard stops still apply."
end

function M.blockedLine(reason: string): string
	return "Blocked · " .. reason
end

-- Worktree clean-up -------------------------------------------------------------

export type Worktree = { path: string, head: string?, branch: string?, main: boolean, bare: boolean, detached: boolean, locked: boolean, prunable: boolean }

-- `git worktree list --porcelain`: the first block is the main checkout.
function M.worktrees(porcelain: string): { Worktree }
	local out: { Worktree } = {}
	local cur: Worktree? = nil
	for line in string.gmatch(porcelain .. "\n", "([^\n]*)\n") do
		line = string.gsub(line, "\r$", "")
		local key, rest = string.match(line, "^(%S+) ?(.*)$")
		if key == "worktree" then
			cur = { path = rest :: string, main = #out == 0, bare = false, detached = false, locked = false, prunable = false }
			table.insert(out, cur :: Worktree)
		elseif cur then
			if key == "HEAD" then
				cur.head = rest
			elseif key == "branch" then
				cur.branch = (string.gsub(rest :: string, "^refs/heads/", ""))
			elseif key == "bare" or key == "detached" or key == "locked" or key == "prunable" then
				(cur :: any)[key] = true
			end
		end
	end
	return out
end

export type WorktreeFacts = { dirty: boolean?, unpushed: number?, pr: string?, busy: boolean }

local PR_STATES = { MERGED = true, CLOSED = true, OPEN = true, NONE = true }

-- Whether the clean-up may remove `wt`, and why; anything unknown keeps it.
function M.cleanupVerdict(wt: Worktree, f: WorktreeFacts): (boolean, string)
	if wt.main then
		return false, "main checkout"
	elseif wt.bare then
		return false, "bare repository"
	elseif wt.detached or not wt.branch then
		return false, "no branch"
	elseif wt.locked then
		return false, "locked"
	elseif wt.prunable then
		return false, "folder is gone"
	elseif f.busy then
		return false, "a chat is still working in it"
	elseif f.pr == nil or not PR_STATES[f.pr] then
		return false, "PR state unknown"
	elseif f.pr == "OPEN" then
		return false, "PR is open"
	elseif f.pr == "NONE" then
		return false, "no PR"
	elseif f.dirty == nil then
		return false, "could not read changes"
	elseif f.dirty then
		return false, "uncommitted changes"
	elseif f.unpushed == nil then
		return false, "could not check commits"
	elseif f.unpushed > 0 then
		return false, f.unpushed .. (if f.unpushed == 1 then " commit" else " commits") .. " not on GitHub"
	end
	return true, if f.pr == "MERGED" then "PR merged" else "PR closed"
end

return M
