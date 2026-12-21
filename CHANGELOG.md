# Changelog

Notable changes to the Linear Taskboard (`linear-todo`) Tern plugin, newest first.

## 0.20.0 — 2026-12-21

### Added

- **The Chats board** (`Linear: open chats board`, or **Chats** in the board's
  header): every open omp chat in a column by its state (Working, Needs you,
  Done, Idle), whether it has an issue or not. A card shows the chat's issue and
  State, omp's todo progress and its subagents. Click the card to jump to the
  chat, or the issue badge to open the issue on the board. Hover a card to peek
  at its last messages. It was the separate `omp-kanban` plugin.
- From the Chats board you can reply to, interrupt and stop chats, start a new
  one, send one message to every idle chat (**Broadcast**), and queue prompts
  that start as slots free up (**Queued**, **Fan-out**, **Max**).
- **List** on the Chats board draws the same chats as rows grouped by state.
- A chat that starts waiting on you posts a system notification while the
  Chats board is open.

## 0.19.0 — 2026-12-12

### Added

- **Search** in the header (or `/`) shows only the issues whose title or ID
  matches, in every view: `192`, `FIX-192` or words of the title in any order.
  `Enter` keeps the search and returns to the board; `Esc` clears it.
- **Unlink chat** in an issue's `⋮` menu removes its chat from the issue, open
  or closed (a **Stopped · Resume** badge too). The chat itself is left as it
  is, and the issue is free for a new chat or auto-start.

## 0.18.0 — 2026-12-12

### Changed

- Auto-start runs a chain of blocked issues unattended. An issue whose chat has
  stopped with an open PR (not a draft, no check pending or red) is handed
  over: it no longer blocks the issues behind it and holds no slot or lane. The
  next chat stacks its branch and PR on that PR and never merges its own.
- The brief has an Unattended section. On an issue labelled `agent` the chat
  never asks: it comments its question on the issue, ends with
  `Needs you: <the question>`, and never settles a product rule the issue's
  `## Decisions` doesn't.
- An issue with a line ending in `: not asked` (a product rule its owner has
  not confirmed) is not ready for auto-start.

## 0.17.0 — 2026-12-11

### Added

- The board writes every open omp chat and its state (Working, Needs you, Ready
  for you…) to its key/value store as `linear-todo.chats`, so a program outside
  Tern (such as an Obsidian dashboard) can list them. Chats that belong to no
  issue are included. It is written only while a board pane is open.

## 0.16.0 — 2026-12-11

### Changed

- The brief has a notes-vault step. When the repo's AGENTS.md names a notes
  vault, the chat searches it for context before asking you, follows its folder
  rules, and writes or updates the chat note AGENTS.md describes before its
  final message. Repos without a vault are unaffected.

## 0.14.0 — 2026-12-09

### Changed

- Plans are no longer approved by you: a reviewer subagent approves them, and
  nothing opens in Plannotator. The chat asks you only when the issue is too
  unclear to plan.
- For risky changes (migrations, dependencies, platform files, sensitive paths,
  rule files, large PRs) the chat stops before the merge and hands over with
  `Needs you: merge <PR>`; you merge it yourself. A production migration is
  applied when you reply `apply` in the chat.

## 0.13.1 — 2026-12-09

### Changed

- Board chats think at `xhigh` instead of `max`. Under omp's `auto` thinking,
  the brief's "ultrathink" ran each chat's whole first run, from plan to PR, at
  `max`. The brief no longer says it, and `plan-mode.yml` sets
  `defaultThinkingLevel: xhigh` for board chats only. A card's **Thinking**
  pick still wins for the chat.
- Reviewers stay on `auto` thinking, as before: `plan-mode.yml` pins them with
  `:auto`, since they would otherwise inherit `xhigh`.

## 0.13.0 — 2026-12-09

### Added

- Kanban cards and List rows show the state of the issue's chat (Working · 8m,
  Needs you, Failed, Ready for you, Idle, Stopped, Blocked), as the Tasks View
  already did. In the List it is a column before the labels.
- The header shows a chip per chat state with how many issues are in it. A
  click on a chip shows only those issues, in every View.
- **Open chat** from every view: the badge on a card or row, the Tasks card,
  the issue view and the first entry of the `⋮` menu.
- **Resume chat**: a closed chat whose omp session is known reads **Stopped ·
  Resume**, and opens that session again in a new tab. It stays until resumed,
  until a new chat takes the issue, the issue is done, or 30 days; a closed chat
  whose session is unknown reads **Stopped** for 24 h.
- **Failed** for a chat whose last turn failed, and **Idle** for a chat that
  finished and that you have looked at. **Needs you** says in its tooltip when
  a prompt could not be delivered.
- Chats you opened yourself are linked to an issue when their first message,
  tab name or title names it. They count for auto-start.
- Several chats on one issue: the most urgent shows, with `+1`; the tooltip
  lists them.

### Changed

- An idle chat reads **Ready for you** until you look at it, then **Idle**.
- **Open pane** is now **Open chat**.
- Chats the board opens go into the Tern session named after the Linear
  workspace, created when missing, each in its own tab. Auto-start no longer
  takes you to the new chat.
- CI watch leaves chats it did not start alone.

### Fixed

- Links are no longer dropped while a pane is briefly not listed (a chat now
  has to be gone for 30 s).
- Chat state no longer freezes when the status loop stops; the board drops chat
  state the window has not refreshed for 15 s.
- CI watch no longer acts before it knows the chats.
- A chat still working on an issue that is already done no longer holds an
  auto-start slot.

## 0.12.0 — 2026-12-09

### Changed

- Chats start without omp's advisor: it reviewed only once a run ended, which
  in an unattended run was after the merge. The pre-merge reviewers now also
  check the work against the approved plan, AGENTS.md and the QA evidence.
- A migration is asked about once: the plan carries its SQL, and approving the
  plan approves writing and applying it. The pre-merge stop fires only if the
  migration changed since.
- PRs carry `## Risk`, `## How to revert` and `## Review` (every reviewer
  finding, fixed or dismissed with a reason) next to Summary and Testing.
- Review is tiered by what the diff touches: docs, text in existing strings or
  tests get no reviewer and no QA; a migration or a path the repo's AGENTS.md
  lists as sensitive gets the security reviewer, and sensitive paths stop
  before merge. Reviewers also get the repo's `REVIEW.md`.

## 0.11.0 — 2026-12-03

### Added

- Kanban cards can be resized from the header: **W −/+** sets the column and
  card width (20–80 characters), **H −/+** the card height in title lines
  (1–12), and **Auto** restores the default. The size is remembered.
- Auto-start checks an issue before its chat opens: the description needs an
  acceptance checklist (`- [ ]`) and no open question (a "TBD", or a line that
  starts with Confirm, Fill in or Decide outside the checklist). An issue that
  fails waits, with a toast saying why, until it is edited.
- Auto-start lanes: two issues that share a `db` label or an `area:` label
  (such as `area:waitlist`) never run at once.
- Auto-start skips an issue blocked by an open issue (toast once, checked again
  every 10 minutes), and starts nothing until the team has a project folder
  (chip `Auto · no folder`) instead of falling back to the board's folder.
- The brief: a fifth hard stop for anything the repo's AGENTS.md says to ask;
  the plan review escalates platform-file changes too; a plan that adds a
  migration puts the team's `db` label on its issue.

### Changed

- Plans no longer wait for you. A `task` subagent reviews each plan against the
  issue and AGENTS.md and approves it, sends it back (at most 2 rounds) or
  escalates it; only escalated plans (migrations, auth, payments, RLS,
  dependencies, more than 15 files, unclear issues) open in Plannotator.
- Chats start with omp's advisor (`omp --advisor`): it reviews each finished
  run against the approved plan, and only its blockers wake a finished chat. A
  repo's `WATCHDOG.yml` sets what it watches for.
- The brief no longer uses skill://show-me (plan diagrams) or skill://visual-pr
  (PR description rewrite): plans and PRs are read by reviewers, not by you.
  The handover still ends with what needs you.
- **Linear: open board** on an already open board brings it into view, also
  when its pane is parked, instead of only saying it is open.
- The plan step takes an issue's `## Decisions` section (written by the
  linear-ticket-drafter skill) as settled and never asks about it again.
- CI watch tells a check only a person can pass (`platform-guard`, or a run
  GitHub holds for approval) from a code failure: the issue shows **Blocked ·
  needs you: … on #N** and the chat gets no message.
- A linked chat whose PR is merged or closed no longer holds an auto-start slot.
- Recent Project folders are kept per team, so auto-start and CI watch run in
  that team's repository. Pick the Project once on a Tasks View card after
  updating; the old shared list is no longer read.

## 0.10.0 — 2026-11-13 (#9)

### Changed

- The board takes its colours from your Tern theme instead of a fixed Linear
  palette, so it follows the theme, light or dark: column wells, cards and
  hairlines; priority (Urgent in the error colour, High in the warning colour,
  Medium in the info colour); linked-chat badges; and the accent tint on the
  active view tab. **+ New issue** is drawn as the theme's primary button.
  Status glyphs, labels and workspace avatars keep Linear's colours. The colour
  scheme follows
  [peterrauscher/tern-linear](https://github.com/peterrauscher/tern-linear).

## 0.9.2 — 2026-11-14 (#10)

### Fixed

- A board gets its API key by itself after a Tern restart, after a plugin
  reload and when it is opened as a new block. It used to stay on
  "Connecting…" until the workspace was added again or **Linear: open board**
  was run.

### Changed

- Hovering a card or row no longer pops up the issue's Linear URL. **Copy
  link** and **Open in Linear** are still in the issue's ⋮ menu.

## 0.9.1 — 2026-11-13 (#8)

### Fixed

- A board whose API key is no longer in the keychain says so and how to add it
  again; it used to show "Connecting…" forever.
- The workspace menu (with **Add workspace…**) opens on a board that has no
  key or no workspace yet; it used to open only once issues had loaded.

## 0.9.0 — 2026-11-08 (#6)

### Added

- **Tasks View**: a third tab beside Kanban and List. One list of open issues
  (started first, then unstarted), with Backlog and Done (last 14 days) folded
  below, and the selected issue's card beside it. Add an issue inline (`a`,
  then `Enter`); hover a row to mark it done or reopen it, send it to the
  Backlog, cancel it, move it or open its menu; `j`/`k` step through issues.
- **Issue card**: edit the title and Markdown description in place, change
  Status, Priority, Assignee and Labels (`S`, `P`, `A`, `L`), and hand the
  issue to an agent with **Model**, **Thinking** and **Project** picks. Models
  come from `omp models --json`; picked folders are remembered (up to 8).
- **Linked chats**: Start and Send to chat link the issue to its chat. Rows and
  the card show the chat's state every second (**Working · 8m**, **Needs you**,
  **Ready for you**, **Stopped**, **Blocked**), and **Open pane** focuses it.
- **Auto-start** (off by default): starts a plan-mode chat for issues labelled
  `agent`, in an unstarted State and assigned to you. It keeps 1–3 chats busy
  (default 2) and starts nothing while Claude usage is at 80% or more. Toggle
  it with the header chip or **Linear: auto-start on/off**; set slots with
  **Linear: auto-start slots**.
- **CI watch**: when a linked chat's PR has failing checks, the Board sends
  that chat the failing check names and the `gh run view <id> --log-failed`
  command, at most 2 rounds per issue; after that, or if the chat is closed,
  the issue shows **Blocked**.
- **Clean up worktrees** (**Linear: clean up worktrees**): lists every worktree
  as **Will remove** or **Keeping** with the reason, and removes only those
  whose PR is merged or closed, with nothing uncommitted or unpushed and no
  chat in them. Never uses `--force`; removing takes two clicks.
- **Labels ▾** in the selection bar adds or removes labels on many issues at
  once.
- Issues load their Linear `branchName`, used to find their PR.

### Changed

- Plans are reviewed in **Plannotator**: board chats start with `omp --plan`,
  write the plan to `.plans/<ID>.md` and open the review in a Tern browser
  block beside the chat. omp's own plan mode stays off in `plan-mode.yml`.
- **Bulk Start** opens one omp chat per issue, each in its own tab (it used to
  open one chat for all of them).
- The ticket brief is about 30% shorter and has hard stops. Planning asks at
  most 5 questions (product scope, hard-to-reverse choices, missing safe
  defaults) through skill://domain-modeling instead of grill-with-docs. Work
  happens in a fresh worktree from `origin/main` through task subagents;
  review is sized by risk (one round, security review only for auth, data,
  RLS or SQL); QA goes to a subagent that returns a PASS/FAIL table.
- `plan-mode.yml` turns on `task.prewalk` and runs the reviewer on Sonnet 5.5
  and the security reviewer on Opus 5.5 for board-started chats.
- Reload open boards after updating: a board loaded before 0.9.0 can't start
  chats in the new window half.

## 0.8.0 — 2026-10-22

### Added

- **▷ Start on several issues** at once, and **Send to chat** to hand issues to
  an open Tern chat or Carly as context (#3).
- The **⋮** issue menu and a split **▷ Start | ▾** (New chat / Send to a
  session) on rows and cards (#3).
- Sub-issues nest under their parent in the List View, with a `done/total`
  progress pill; Kanban cards show `↳` parent hints (#3).
- The issue view is laid out like Linear's issue page: breadcrumb,
  sub-issues, activity with comments, a properties sidebar and copy buttons
  for the link, ID and git branch (#4).

### Changed

- Shorter Start and Send to chat messages that leave unset fields out, and a
  workflow brief that keeps the Linear issue updated, runs a quick QA,
  auto-merges by default and hands over with a visual PR summary (#5).

## 0.7.0 — 2026-10-22

### Added

- **▷ Start** an issue in a new omp chat in plan mode (#2).
- **✨ Rewrite** a new issue's description with the default model (#2).
- A **+ New issue** button in the header, multi-select with a bulk bar, a
  click menu and collapsible columns (#2).

### Fixed

- Accent colours in the board pane, refocusing the title after the
  description, scrolling long descriptions in the create modal, and the
  template list's position (#2).

## 0.4.0 — 2026-10-21

### Added

- First release: one Linear team as a Kanban or List board with a Mine
  toggle, moves, renames and cancels with one-step undo, and a Linear-style
  create modal with templates (#1).
