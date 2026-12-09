# Chat status on the Board: Kanban and List (0.13.0)

Status: **plan only, nothing implemented**. Revision 4: new chats open in the workspace's Tern session (4.6, decision D5). Approve, or change D2, D3 or D5 in section 9.

Changed in revision 4: section 4.6, its checks (8.6) and decision D5. Revision 3 added: open or resume the chat from every view (4.1), the Failed kind (4.2), the session id on each link and Resume (4.3).

## 1. What already exists

Most of the pipeline is there since 0.9.0; only the Tasks View draws it.

| Piece | Where | State today |
| --- | --- | --- |
| Link an issue to a chat | `window.luau` `link()`, kv `linear-todo.links` `{[issueId] = pane}` | Written by Start, auto-start, bulk Start, Send to chat, CI watch's send. One pane per issue. |
| Read chat state | `window.luau` `pushAgents()`, 1 s timer | `cx.agents:list()` + `cx.session:panes()`, pushed to boards as `{act = "agents", agents = {{issue, pane, state, cwd?}}}` on change or every 4 s. |
| Hold it in the board | `host.luau` `state.agents`, `linkedStates()` | Per issue `{pane, state, since, cwd}`. Feeds auto-start slots (`Model.busySlots`), lanes, CI watch, worktree clean-up. |
| Labels | `model.luau` `agentKind` / `agentLine` | working → **Working · 8m**, waiting_input → **Needs you**, idle → **Ready for you**, exited → **Stopped**; CI watch adds **Blocked · reason**. |
| Draw it | `host.luau` `taskRow`, `Detail.card` | Tasks View row and card only. `card()` (Kanban) and `row()` (List) draw nothing. |

So the feature is: draw the existing state on Kanban and List, add a summary and a filter, and fix how chats get linked and kept fresh.

## 2. Why `linear-todo.links` was empty

Checked against omp's session files and Tern's daemon log for the auto-started chat (FIX-111):

- 02:46:09 auto-start opened the chat. omp titled it `LEGAL: Write Terms of Use and Privacy Notice`: **no issue id in the title**.
- 03:04:11 plugins reloaded; 03:05:33 that chat got SIGHUP (its pane closed).
- 03:07:05 a second chat started with the same Start prompt, titled `TERMS: Write Terms and Privacy Notice`; SIGHUP at 14:05:08.

`pushAgents` deletes a link the first tick its pane is neither an agent nor in `cx.session:panes()`. Both panes were closed, so `{}` is what the code is written to leave. It is by design, and it is the gap: a closed chat leaves no trace on the board.

Failure modes found in the code:

| # | Failure | Cause | Verified |
| --- | --- | --- | --- |
| L1 | Closed chat vanishes from the board | Link pruned on the first tick the pane is gone | Yes (above) |
| L2 | Chats not opened by the board are never linked: a manual `omp`, `omp --resume` of a closed board chat, a `tern://omp` link | No discovery exists; links come only from Start / Send | Yes (code) |
| L3 | Matching by issue id in the title would miss board-started chats | omp auto-titles are `CODE: summary`, without the identifier | Yes (both titles above) |
| L4 | A second Start or Send on an issue hides the first chat | `links[issueId] = pane` overwrites | Yes (code) |
| L5 | Links may be wiped when panes are briefly not listed: window start before the daemon's panes attach, a remote host reconnecting, the tick right after `cx.agents:start` | Same immediate prune | [INFERENCE] not reproduced |
| L6 | A second window whose sessions lack the chat prunes the first window's links | Each window half runs its own timer over the shared kv; pane ids are per window | [INFERENCE] from the API docs |
| L7 | The status loop can stop for good, leaving the last state frozen | `sample()` re-arms its timer **after** the work (`window.luau:258-264`); a tripped budget cannot be caught by `pcall` (docs, concepts/runtime, "A tripped budget"), so the re-arm never runs | Yes (code + docs); not reproduced |
| L8 | A frozen or dead window half keeps **Working** on screen and keeps auto-start slots held | The board keeps the last push with no age | Yes (code) |
| L9 | CI watch can block an issue as "chat closed with red CI" before the first push arrives | `ciTick` reads `state.agents` without checking `agentsSeen` | Yes (code); not reproduced |

## 3. Research

### 3.1 Status signals

Sources: `tern docs` (reference/api-window, reference/events, concepts/runtime), Carly's `help()`, `help('cx.agents')`, `help('cx.session')`, `help('AgentBlock')`, `help('Agent')`, `help('PaneInfo')`, live reads of the three open chats, and the two installed plugins.

| Signal | Gives | Robust? | Use |
| --- | --- | --- | --- |
| `cx.agents:list()` → `state` | `working`, `waiting_input`, `idle`, `exited`; every session; agent blocks and shells running omp | **Yes.** Pollable, survives reload, same source as Tern's Agents widget (progress OSC 9;4, ask overlay) | Source of truth (already used) |
| `PaneInfo.alert` (`cx.session:panes()`) | An unseen alert on the pane; Tern clears it when you look | Yes, pollable; tern-sidebar builds its green "finished until you look" dot on it | Splits `idle` into finished-unseen and seen |
| `AgentBlock.delivery_error` | Why a queued prompt could not be delivered; such a chat reports `waiting_input` | Yes, pollable | Tooltip on Needs you |
| `agent_state` event | `{pane, old, new}` | Partly: at most every 250 ms, only while listening, the first look after a load only learns, a change that reverts is lost | Wake-up only (4.4) |
| `agent_finished` event | `done` / `failed` / `exited` / `closed` | Event only; a turn ending while a prompt is queued is not reported | Wake-up; its `failed` is kept in kv for the Failed label (4.2) |
| `PaneInfo.busy` / `at_prompt` | Shell-level busy and prompt | Coarser than `state` (no "needs you") | Not used |
| `AgentBlock.last_message` | Last assistant text | Read as nil for all three live chats, one idle after 297 messages | Not used |
| `Agent:tocarly("finished", msg)` | Sends Carly a message when a turn ends, once, within 12 h | Notifies Carly; nothing comes back to the plugin | Not usable |
| `command_started` / `command_finished` | Shell commands (OSC 133) | Not turn-level | Not used |
| `tern inspect --json` (`working`, `omp_session_file`) | Daemon view, per pane | A process per call (about 70 ms) | Not for status; gives each link its omp session id (4.3) |
| `cx.agents:transcript(pane, {last = 1000})` | The chat from its first user message | Measured 0.3 ms (11 msgs), 0.9 ms (34), 8 ms (297) | Linking, read once per chat |

Installed plugins: **tern-sidebar** paints Tern's own dots and adds the finished dot from `PaneInfo.alert`; **tern-tab-status** polls every 750 ms plus events and tracks "read" itself; in `~/.omp/extensions/tern-plugins` only hermes-bridge reads agents. None ties a chat to a work item.

### 3.2 awesome-tern review

A Sonnet 5.5 agent read `theblazehen/awesome-tern` (263 plugins listed; 18 read in source, 24 searched, the rest unrelated). The source citations below are its report and were not re-read by me; what I checked myself is marked.

| Plan choice | Best found | Verdict |
| --- | --- | --- |
| Signal: `agents:list()` + `alert` | The same pair in omp-session-board, tern-objectives, tern-control-room, tern-agent-nav, workspaces-sidebar | **Stands** |
| Poll only, no events | Poll plus `agent_state` / `agent_finished` / `focus` as wake-ups (tern-agent-radar, overseer, omp-session-board, tern-objectives). Radar measured background-window timers firing 11 s late on Tern 0.9.14; not confirmed on 0.9.45 | **Changed**: events added as wake-ups (4.4) |
| Timer loop | Others re-arm the timer before the work; readers expire the feed after about 15 s (tern-todo, omp-session-board, tern-control-room) | **Changed**: L7, L8 (checked in our code and the docs) |
| Linking by kv + tab name, title, first message | tern-todo, omp-session-board and switchboard also store the **omp session id** on the link (`tern inspect --json` → `omp_session_file`, field checked here) | Adoption **stands**; session id **added** (4.3) |
| Window → host by `cx.session:event` | Identical everywhere. Host → window: tern-todo and tern-swarm use `cx:open("scheme://…")` + `tern.route.link` instead of sentinel titles | **Stands**; this feature adds no new host → window request |
| Prune after seen, then missing 30 s | Overseer publishes live panes per window to kv with a TTL: more kv traffic for the same result | **Stands** |
| Badge drawn by the block | Same in every comparable | **Stands** |

Also taken from the review: the undelivered prompt (4.2) and re-measuring the tick with more chats (8.2); others report 7–80 ms for `agents:list()` with a dozen agents.

## 4. Design

### 4.1 What you see

```
Fixit Co. FIX ▾  [Kanban][List][Tasks] [Mine] [Auto · 1/2]  ● 1 Needs you  ● 1 Ready for you  ● 2 Working   165

Kanban card                              List row
┌──────────────────────────────────┐     ☐ ▮▮▮ FIX-111 Write Fixit's Terms…   ● Needs you      legal  JL ▷ ⋮
│ ☐ FIX-111  ● Needs you     ▷ ⋮ JL│     ☐ ▮▮  FIX-112 Rate-limit sign-in     ● Working · 8m   api    JL ▷ ⋮
│ Write Fixit's Terms of Use and…  │     ☐ ▮   FIX-113 Fix amount_gbp drift                    db     JL ▷ ⋮
│ ▮▮▮ ◐ legal                    ▷ │
└──────────────────────────────────┘
```

- **Card badge** (Kanban): after the identifier, a dot and the label. The card gets `data-chat=<kind>` for a left accent on Needs you, Blocked and Ready for you.
- **List column**: the same badge in a fixed-width cell before the labels, so it reads as a column. The cell exists only while some issue on the board has a chat.
- **Open the chat from any view**: one action on every place an issue shows.
  - The badge on a Kanban card, a List row and a Tasks row (and the Tasks row's glyph, as today).
  - **Open chat** in the Tasks card (today "Open pane") and in the issue view's header.
  - **Open chat** as the first entry of the issue's ⋮ and click menu.

  It focuses the chat's pane, in whichever tab it is. When the chat is closed and its session is known, the same places read **Resume chat** and open that session again in a new tab (4.3). `+1` after the label when the issue has more chats; the tooltip lists them.
- **Header summary**: one chip per kind with a count over the issues shown (after Mine): Needs you, Blocked, Failed, Ready for you, Working, Idle, Stopped. Zero counts are hidden; no chats, no chips.
- **Filter**: each chip is a toggle. On, all three views show only issues whose chat is of that kind. One at a time, not saved. An active chip stays visible at `0` so it can be turned off.
- **Tasks View and card**: same helper, so they gain Idle, Failed, `+1` and Resume.

### 4.2 Status model

One issue shows one chat state: the most urgent of its chats.

| Tern says | Extra | Kind | Label | Colour | Your "…" |
| --- | --- | --- | --- | --- | --- |
| CI watch blocked the issue | – | `blocked` | Blocked · reason | error | – |
| `waiting_input` | – | `needs` | Needs you | warn | waiting on me |
| `idle` | its last turn failed | `failed` (new) | Failed | error | – |
| `idle` | `alert` set | `review` | Ready for you | accent | finished |
| `working` | – | `running` | Working · 8m | info | working |
| `idle` | seen | `idle` (new) | Idle | muted | idle |
| `exited`, or the pane closed | – | `stopped` | Stopped, or **Stopped · Resume** when its session is known | muted red | exited |
| no chat | – | – | nothing | – | – |

Urgency for several chats, and the summary's order: Needs you, Failed, Ready for you, Working, Idle, Stopped. Blocked overrides, as today.

**Failed turn.** Only the `agent_finished` event says a turn failed, so the window half keeps it: kv `linear-todo.failed` `{[pane] = true}`, set on `result == "failed"`, cleared when that chat works again or its pane goes. Unlike Ready for you it stays after you look, until the chat works again. A turn that fails during a plugin reload is missed and reads Ready for you. What omp reports as failed is checked before any code (8.4).

**Undelivered prompt.** Tern also reports `waiting_input` when a prompt could not be delivered (for example omp needs updating). The label stays **Needs you**; the tooltip reads "Prompt not delivered: <reason>" from `delivery_error`.

The one change to existing labels: `idle` is now **Ready for you** only until you look at the chat, then **Idle**. Today it stays Ready for you forever. Tern reports one `idle`; `alert` is the only pollable thing that tells "just finished" from "sitting there".

Unchanged: auto-start, lanes and CI watch keep reading the raw Tern state (`linkedStates`, `ciStep`), not the kind.

### 4.3 Linking

Two kinds of link; the board treats both as "this issue's chat".

1. **Explicit** (as today): Start, auto-start, bulk Start, Send to chat, CI watch's send. kv `links`, by issue id, now a record `{pane, session?, cwd?, started?}` (`started`: Start opened it; a bare pane number from before 0.13.0 still loads).
2. **Adopted** (new, fixes L2, L3): for every agent in `cx.agents:list()`, read once and cached by pane in window memory (not in kv):
   - the first identifier (`[A-Z][A-Z0-9]*-<n>`) in the tab's name, else in the pane title; else
   - the first user message (`cx.agents:transcript`): `Start working on Linear issue <ID>:`, `Here is Linear issue <ID>:` or `Here are N Linear issues: <ID>, <ID>.` exactly; any other message, the first identifier on its first line.
   The window sends identifiers; the board resolves them against its own issues and drops unknown ones, so `UTF-8` or `GPT-4` never match. Tab name and title are re-read when they change (a rename links a chat), the transcript until the chat has a user message. At most 2 transcript reads per timer tick; none on an event.

Several chats per issue (L4): the window groups rows by issue and sends the primary plus `more = n`. Primary: the explicit link while it is an agent, else the most urgent, else the newest pane. `state.agents[id]` stays one record, so auto-start, CI watch and the Tasks View need no change.

Pruning (L1, L5, L6): a link is dropped only when this window half **saw its pane alive and then missed it for 30 s**, or got `pane_closed` for it. A window that never saw the pane never prunes it. A link that is absent is not pushed (as today). A link nobody ever sees again stays in kv until a new link for the issue overwrites it (a few bytes; marked as a shortcut).

Session id: each link, explicit or adopted, gets its chat's omp session id. The window half runs `tern inspect --json` (async, about 70 ms; tern-tab-status runs it the same way from its window half on this machine) and takes the uuid from the pane's `omp_session_file`, with the chat's folder at that moment. It runs once when the window half loads, and while a linked chat has no id yet, at most every 5 s. Local panes only: a remote pane's ids do not match `tern inspect`'s. It serves two things:

- **Resume** (below).
- **Restart check**: on the first answer after a load, an explicit link whose pane now runs a different session is treated as closed (the pane id went to another chat). After that the link follows its pane.

Closed chat (D1): when a link is pruned the window moves it to kv `linear-todo.ended` `{[issueId or identifier] = {at, session?, cwd?, started?}}` and pushes `{state = "exited", ended, resume?}` with no pane.

- With a session id the issue shows **Stopped · Resume** (tooltip "Chat closed 2h ago"). Resume opens a new tab in the stored folder with `cx.layout:new_tab({cwd, command})`, running `omp --resume <id>`, with the board's `--config …/plan-mode.yml` when Start had opened the chat. The id goes on the command line only when `Model.safeArg` accepts it. The new pane is linked to the issue and the entry removed.
- Without one (a remote chat, a non-omp agent) it shows plain **Stopped** for 24 h.
- An entry also goes when a new chat links the issue (a session you resumed by hand is adopted by its first message), when the issue is done or leaves the board, or after 30 days.

`exited` already means "no slot, lane free, CI watch blocks on red CI" everywhere, so nothing else changes.

Open chat: the board asks the window half through the existing focus request (kv `linear-todo.focus`, `Model.FOCUS_TITLE`), now `{pane}` to focus or `{resume = key}` to resume.

Adopted chats and automation (decision D2): they count for auto-start (the issue is not started again, its lane and slot are held), and CI watch **never messages** them: no prompts into a chat you opened by hand.

### 4.4 Updates and cost

The 1 s window timer stays the source of truth. Three changes around it:

1. **Re-arm first** (L7): `tick` calls `tern.timer(1000, tick)` before `answer` and `pushAgents`, so a budget trip costs one tick, not the loop.
2. **Events as wake-ups**: `agent_state`, `agent_finished` and `focus` call `pushAgents`; `pane_closed` also prunes exactly. They carry no state of their own: the handler reads the same lists the timer does, so a missed event costs at most 1 s. They cut the delay to about 250 ms and keep the board current if a background window runs its timers late.
3. **Stale state expires** (L8): the board stamps each push (`state.agentsAt`). Older than 15 s (the heartbeat is 4 s), it clears `state.agents` and `agentsSeen`: badges and chips go, auto-start waits (it already waits while `agentsSeen` is false), and **CI watch waits too** (L9: `ciTick` returns while `agentsSeen` is false). Checked when the board draws and when auto-start or CI watch run.

Cost:

- Poll: `panes()` + `agents:list()` measured **0.32 ms** per tick with 5 panes and 3 agents on Tern 0.9.45. To re-measure with more chats (8.2). No process, no network.
- Linking: one transcript read per new chat (0.3–8 ms), capped at 2 per tick; the window budget is 50 ms per call.
- Session ids: one `tern inspect --json` per window-half load and per new link (about 70 ms, in a process, off the UI thread).
- Push: only when the signature changes (now including `alert`, `more`, `ended`, `resume`, `failed`, `delivery_error`) or every 4 s (existing heartbeat, and the Working minutes).
- Board: one re-render per push, as the Tasks View already causes. The badge adds one node per linked issue.

### 4.5 Edge cases

| Case | Behaviour |
| --- | --- |
| Chat closed | **Stopped · Resume** until it is resumed or replaced, the issue is done, or 30 days pass; plain Stopped for 24 h without a session id. Issue State never changes. |
| omp exits, pane stays (omp typed in a shell) | Stopped; Open chat focuses the pane, as today. |
| `/new` or `/resume` typed inside a linked chat | The issue keeps showing that pane; a later Resume reopens the session first linked. Not handled. |
| Several chats on one issue | Most urgent shown, `+n`, tooltip lists all; click focuses the shown one. |
| One chat on several issues (bulk Send) | Each issue shows that chat. |
| Prompt not delivered | Needs you, with the reason in the tooltip. |
| Window half stops or is slow | After 15 s the board shows no chat state and automation waits; it returns with the next push. |
| Chat on another host, board local | Works: `cx.agents:list()` covers every session; a host that drops and returns within 30 s keeps its links. |
| Board on a remote host | State shows through adoption (events cross hosts). Start / Send from such a board stay broken as today: their kv hand-off is per machine. Not fixed here. |
| Second window | Each window's boards show the chats that window sees; it no longer prunes the other's links. |
| Plugin reload, window half | Links come back from kv, adoption is re-read (2 chats per tick), first push within 1 s. |
| Plugin reload, host half | `state.agents` refills within 4 s. **Working · 8m restarts at 0**: `since` lives in the block's memory. Unchanged, not fixed. |
| Tern restart | Tern reopens omp panes on their sessions (`omp --restore`, docs: the reopen filter), so links survive. A link whose pane came back as another chat is caught by the restart check and shows Stopped · Resume. |
| Issue not on the board (done > 14 days, other team) | Row ignored by the board. |
| Filter on, last match changes kind | Board empties; the chip stays at `0` to turn off. |
| Non-omp agents (claude, codex over ACP) | State works; adoption by tab name or title only (no transcript). |
| Carly | Never linked, as today. |

### 4.6 Where a new chat opens: the workspace's Tern session

Every chat the board opens (Start, bulk Start, auto-start, Resume) goes into the Tern session of the board's Linear workspace, each in its own tab. Send to chat and adopted chats stay where they are, and so does the board.

- **Which session**: the first Tern session whose name matches the workspace, ignoring case, spaces and punctuation: its Linear name (`Fixit Co.`), that name's first word (`Fixit`, so a session you named `FIXIT` is used), its URL key (`fixit-co`) or the team key (`FIX`). None: one is created, named as Linear names the workspace (D5).
- **Session exists**: the chat starts as today (`cx.agents:start`, `how = "tab"`) and, when it is not already there, moves with `cx.layout:move_to_new_tab(pane, session, {focus})`. The pane id stays, so the link is unchanged.
- **Session missing**: `cx.sessions:create({name, cwd})` makes it with one shell tab in the chat's folder; the first chat takes that tab (`how = "replace_if_alone"`), so no empty tab is left.
- **Your view**: Start and Resume take you to the chat, as Start does today. Auto-start leaves you where you are: it moves the chat without focus, and after creating a session it switches back.
- **It cannot move** (the session is locked, the move is refused, the create fails): the chat stays where it opened and a toast says so. A chat is never lost over this.

| Case | Behaviour |
| --- | --- |
| Several Linear workspaces | Each has its own session. |
| You rename the session to something that no longer matches | The next Start creates a new one. Not tracked by id. |
| Two sessions match | The first in Tern's order. |
| Board on a remote host | As today: the chat opens on the window's current host, in the session shown. Not handled. |

## 5. Changes by file

- **`model.luau`**
  - `agentKind(state, unseen, failed)`: `idle` → `failed` when its last turn failed, else `review` when unseen, else `idle`. `agentLine`: `idle = "Idle"`, `failed = "Failed"`, `stopped` with a session → `"Stopped · Resume"`.
  - `sessionId(path) -> string?`: the uuid of an `omp_session_file`.
  - `resumeCommand(dir, session, started) -> string?`: nil when the id is not safe on a command line.
  - `linkCheck(storedSession, paneSession, firstLook) -> "keep" | "update" | "closed"`: the restart check.
  - `chatIdents(tabName, title, firstUserText) -> {string}`: the rules of 4.3.
  - `chatPick(rows) -> row, more`: the primary of an issue's chats.
  - `linkSweep(links, alive, seen, missingSince, now) -> {drop}`: the prune rule.
  - `chatCounts(kinds, issues) -> {[kind] = n}`.
  - `columns(..., opts)`: `opts.only: {[issueId]: boolean}?` beside `opts.mine`.
  - `AGENTS_TTL = 15`.
  - `sessionFor(sessions, orgName, urlKey, teamKey) -> id?`: the matching rule of 4.6.
- **`window.luau`**
  - `sample()`: re-arm before the work.
  - `pushAgents`: read `alert` from the panes it already lists and `delivery_error` from the agents; adoption cache; group by issue with `chatPick`; `linkSweep` instead of the immediate prune; kv `ended` and `failed`; rows `{issue? | ident?, pane?, state, cwd?, unseen?, failed?, more?, adopted?, ended?, resume?, error?}`.
  - `resolveSessions(cx)`: the `tern inspect --json` read, `linkCheck`, the session id and folder onto links and the adoption cache.
  - `tern.on` for `agent_state`, `agent_finished` (also records a failed turn), `focus`, `pane_closed`.
  - The focus request: `{pane}` focuses as today; `{resume = key}` opens the tab, links it and removes the `ended` entry.
  - `place(cx, pane?, auto)`: finds or creates the workspace's session and moves the chat there (4.6); used by the Start handler and Resume.
- **`host.luau`**
  - `agents` handler: stamp `agentsAt`; resolve `ident` rows to issue ids; keep the new fields.
  - Expiry of stale state in `view`, `autoTick`, `ciTick`; `ciTick` returns while `agentsSeen` is false and skips sending to an adopted chat.
  - `chatBadge(state, id)`: the kind and line now inline in `taskRow` and the card; used by `card()`, `row()`, `taskRow`, `Detail.card`.
  - `header()`: the summary chips. `state.chatFilter`, action `chat-filter=<kind>`; `columnsOf` passes `only`.
  - Action `chat=<id>` → open chat: `focusPane` when the row has a pane, else the resume request. Used by the badge, the Tasks glyph and `pane` pill, the card's button (`intent == "pane"`, now labelled Open chat / Resume chat), a new button in the issue view's header and a new first entry in `menuItems`.
- **`styles.css`**: `.lt-chat` badge, its `data-kind` colours from the existing `--lt-*` tokens, `[data-chat]` card accent, `.lt-chatsum` chips, the List cell.
- **`plugin.toml`**: 0.13.0.

No new dependency, no new command. New kv keys: `linear-todo.ended`, `linear-todo.failed`; `linear-todo.links` values become records.

## 6. Tests (`selftest.luau`)

All new logic is in `model.luau` so the existing in-Tern self-test covers it.

- `agentKind`: update the `idle` case; add `idle` + unseen → `review`, `idle` seen → `idle`, `idle` + failed → `failed` whether seen or not, `working` + failed → `running`; `agentLine("idle") == "Idle"`, `agentLine("failed") == "Failed"`, stopped with and without a session.
- `sessionId`: a Windows path and a POSIX path give the uuid; nil, `""`, `tern.json.null` and a name without a uuid give nil.
- `resumeCommand`: with and without the board's config; an id with a space, a quote or `;` gives nil.
- `linkCheck`: same session → keep; different on the first look → closed; different later → update; no stored session → update; pane without a session → keep.
- `sessionFor`: `FIXIT`, `fixit co`, `Fixit Co.`, `fixit-co` and `FIX` all match workspace `Fixit Co.` / `fixit-co` / `FIX`; `Default` and `Fixture` do not; two matches give the first; an empty list and an empty name give nil.
- `chatIdents`: Start prompt; single Send prompt; bulk prompt returns all ids; an identifier inside the issue title of a Start prompt is not adopted (`FIX-111: follow-up to FIX-106` → only FIX-111); tab name beats title beats message; `UTF-8 notes` returns `UTF-8` (the board drops it); omp's `LEGAL: Write Terms…` title returns none; empty and nil inputs.
- `chatPick`: explicit link wins while alive; otherwise needs > failed > review > running > idle > stopped; `more` counts the rest; one row; an exited explicit link loses to a live adopted one.
- `linkSweep`: never seen → kept; seen and missing 29 s → kept; 30 s → dropped; back before 30 s → timer reset; `pane_closed` → dropped at once.
- `chatCounts`: counts per kind over the given issues only; blocked counted as blocked, not by its chat.
- `columns` with `only`: keeps only listed ids; combines with `mine`; `nil` is no filter.
- `busySlots` / `autoCandidates`: an `exited` row with no pane holds no slot and frees its lane (guards D1); an adopted `working` row holds one (guards D2).

The timer order, the event handlers, the expiry and the session placing are wiring in the two halves; they are checked live (8.8), not in the self-test.

## 7. Docs

- **README.md**: What's new 0.13.0; Views (badge, column, summary, filter); rewrite **Linked chats** (the seven labels, opening the chat from any view, Resume, how a chat gets linked including by hand, several chats, closed chats, what adopted chats do and do not get).
- **docs/sync-model.md**: the `agents` push shape, adoption, the session id and the restart check, the focus / resume request, the prune rule, the 15 s expiry, the event wake-ups, the kv table (`links` records, `ended`, `failed`); correct "shows the state on the Tasks View's rows and card only".
- **GLOSSARY.md**: add **Linked chat** (explicit or adopted).
- **CHANGELOG.md**: `## 0.13.0` Added (badge, column, summary, filter, Open chat from every view, Resume chat, Failed, adoption, several chats), Changed (Ready for you becomes Idle once seen; Open pane is now Open chat), Fixed (links no longer dropped while a pane is briefly unlisted; chat state no longer freezes when the status loop stops; CI watch no longer acts before it knows the chats).
- Chats opening in the workspace's session: README (Start, Auto-start), docs/sync-model.md (the Start hand-off), CHANGELOG `Changed`.

## 8. Verification

Before any code, each in the running Tern:

1. `PaneInfo.alert` turns true for a chat that finishes in a background tab and false after a look. If not, fall back to tern-tab-status's way (`agent_finished` sets unseen, `focus` clears, window memory).
2. Time `panes()` + `agents:list()` with 6 or more chats open. Above 5 ms, poll every 2 s and lean on the events.
3. `cx.layout:new_tab({cwd, command = "omp --resume <id>"})` reopens a closed session, `cx.agents:list()` lists it, and whether the id is found from another folder. If not, fall back to `cx.hosts:terminal`, and to the session file's path.
4. What omp reports as `failed`: force an error turn, and interrupt a turn with Esc. If an interrupt reports `failed`, I stop and ask you before shipping the label.
5. `cx.layout:focus` on a chat in another Tern session switches to it. If not, `cx.sessions:switch` first.
6. Sessions: `move_to_new_tab(pane, session, {focus = false})` on a chat just started keeps its pane id, still delivers its first prompt and leaves the view alone; `cx.sessions:create` then `how = "replace_if_alone"` leaves one tab. If a moved chat loses its prompt, switch to the session before starting instead and switch back for auto-start.

After the build:

7. `Linear: self-test` in Tern (no Luau runner is installed).
8. Copy to `~/AppData/Roaming/Tern/plugins/linear-todo` (it is a copy, not a link), `tern plugin reload linear-todo`. Live, on a throwaway issue: Start → the chat opens in the workspace's session (created the first time) and reads Working on card and row; an ask → Needs you; finish in a background tab → Ready for you, look → Idle; a failed turn → Failed; click the badge from Kanban, List, Tasks, the issue view and the ⋮ menu → the chat is focused; close the tab → Stopped · Resume, click → the session reopens in a new tab and its state returns; auto-start → the chat lands in the workspace's session and the view stays; a manual `omp` with "work on FIX-n" → adopted; two chats → `+1`; each summary chip filters; reload the plugin mid-run → states return; stop the window half's push for 20 s → badges clear and return.
9. `tern restart` with two linked chats open: each issue still shows its own chat.

## 9. Decisions

- **D1 Closed chat.** Settled by your D4 answer: **Stopped · Resume** until resumed, replaced, the issue is done, or 30 days; plain Stopped for 24 h only when no session id is known.
- **D2 Adopted chats.** (a) Show them, count them for auto-start, never CI-message them [recommended, used unless you say otherwise]. (b) Show only. (c) Treat exactly like a Start chat.
- **D3 Idle vs Ready for you.** (a) Split on seen/unseen [recommended, used unless you say otherwise]. (b) Keep one label, Ready for you, for every idle chat.
- **D4 Extras.** Settled: session id and Resume yes, with Open chat from every view; Failed label yes; tab naming no.
- **D5 Name of a session the board creates.** (a) As Linear names the workspace, `Fixit Co.` [used unless you say otherwise]. (b) Its first word in capitals, `FIXIT`. Either way an existing session named `FIXIT` is found and used.

## 10. Not doing

- Moving the board's requests to the window from sentinel titles to `cx:open` + `tern.route.link`: cleaner, but this feature adds no new request.
- Per-window pane lists in kv with a TTL (Overseer): the 30 s rule gives the same result without kv traffic.
- Keeping the Working timer across a reload (tern-agent-radar keeps it in kv): cosmetic.
- An omp extension that reports state to a file (omp-session-board): a second thing to install and maintain.
- Sorting by chat state, a saved filter, keys for the filter.
- The board's own tab showing attention (`cx:status`).
- Fixing Start / Send from a board on a remote host.
- Naming a chat's tab after its issue: omp's own titles stay.
- Following `/new` or `/resume` typed inside a linked chat to its new session.
- A key for Open chat: clicks only, as asked.

## 11. As built (0.13.0)

Checked in the running Tern before and after the build; where this differs from the sections above, this is what the code does.

- **Seen** is kept by the plugin (kv `linear-todo.marks`): Tern's `alert` turns on for a turn that ends out of sight but stays on after a look, so an idle chat reads Ready for you until its pane has had the focus.
- **Several chats**: the Issue shows the most urgent one (4.2); the chat the board started wins only among equals.
- **Session ids** are read again every minute, so a link's session follows its pane.
- **A missing workspace session** is created, the chat moves in with `move_to_new_tab`, and the session's own first tab is then closed. `replace_if_alone` is not used.
- **CI watch** leaves chats the board did not start alone entirely: no `gh` call, no message, no Blocked.
- **Failed**: an interrupted turn is reported as done, so it never reads Failed. No failed turn could be produced to see the label live.
- Measured: `panes()` + `agents:list()` 0.55 ms with 6 chats; `omp --resume <id>` finds a session from any folder; `cx.layout:focus` switches the Tern session.
- Not run: auto-start placing a chat end to end (its parts were: a move without focus, the focus returning), the 15 s expiry with a stopped window half, `tern restart`.
