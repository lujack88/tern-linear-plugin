# Linear Taskboard

A Tern pane that shows one Linear team's work and edits it in place.

## Language

**Issue**:
A Linear issue of the active Workspace's team: the unit of work shown on the Board.
_Avoid_: Task, card, ticket, todo

**State**:
One of the team's Linear workflow states (Backlog, Todo, In Progress, Done, …); each visible State is one column or group.
_Avoid_: Lane, status, column (for the State itself)

**Board**:
The pane showing the active Workspace's team: its visible States and their Issues.
_Avoid_: Taskboard (for the pane)

**View**:
How the Board is drawn: Kanban (a column per State), List (a group of rows per State) or Tasks (one list of Issues, Backlog and Done folded below, with the selected Issue's card beside it). "Tasks" names this View only; its Issues are still Issues.
_Avoid_: Mode, layout, tab

**Workspace**:
A Linear workspace (organization) added to the plugin, with its API key and the one team its Board shows; one Workspace is active at a time.
_Avoid_: Setup, account, connection, organization (in the UI)

**Auto-start**:
The Board starting a chat for an Issue without a click.
_Avoid_: pickup, queue

**Blocked**:
A linked chat's state when the Board stopped automatic work on its Issue and needs you.
_Avoid_: failed, stuck

**Linked chat**:
The omp chat working on an Issue: linked by Start or Send to chat, or picked up because its first message, tab name or title names the Issue.
_Avoid_: session (Tern's and omp's word), agent, thread

**Chats board**:
The pane showing every open omp chat by its state, linked to an Issue or not.
_Avoid_: Kanban (a View of the Board), omp Kanban, orchestrator

**Queued prompt**:
A prompt on the Chats board that becomes a chat once a slot is free. It belongs to no Issue.
_Avoid_: Backlog (a State), task, Auto-start (which starts Issues)
