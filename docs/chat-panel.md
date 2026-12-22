# Panel in Chat

A Panel is a Team with a chain of command. The **Boss** and up to three
**Captains** (the leads) take your untagged messages, plan together as a Team
would, and dispatch tasks to the other seats (the **members**). Members work
only on what a lead dispatches to them or on a message you tag them in, and
they finish their turn when their task is done.

Panel is the Team run setting `structure`: `"team"` (the default, unchanged)
or `"panel"`, sent in `execution` with `configure_team`. Everything in
[Team in Chat](chat-team.md) still applies unless this page says otherwise:
parallel members, private histories, the workspace write gate, approvals,
the Blackboard, the Team task list, run limits, persistence and recovery.

## In the picker and the transcript

The roster picker (the model chip beside Send) shows a **Team | Panel**
control under the seat strip whenever the roster is a Team. In a Panel the
same row has the selected seat's **rank** menu, and each lead's seat chip
carries its rank: a crown for the Boss, a star for a Captain. Naming a new
Boss makes the old one a Member, so a Panel always has exactly one; the Boss
steps down only that way, and a fourth Captain is refused. Switching to Panel
makes the first seat the Boss when none is chosen. A running Team keeps its
structure until it is stopped. Presets save the ranks and the structure;
older presets apply as a Team of members.

On the Mac, each dispatched lane is drawn as one card where its first row
would stand: the member's provider mark, name, model and task over a window
of its rows, rimmed in its provider's accent and stronger while it runs. The
window grows with the rows up to a cap, then scrolls and follows the newest
row, so a finished lane shows how it ended. The chevron (or a double-click
on the header) shows every row; Stop stops that member only. A lead's own
rows, and the turn's changed-files table, which still lists a lane's edits,
stay in the main column. A jump to a lane's row lands on its card. Team chats
draw exactly as before. When one lead dispatches more than one lane in a
turn, the Mac and the companion gather their cards into one Fleet card, with
a provider icon per lane to pick which lane it shows
([Fleets in Chat](chat-fleet.md)).

The iPhone and iPad companion shows the Team/Panel control and ranks for a
Mac whose remote options are version 6 or later, where Team members carry
`rank`; for an older Host it sends neither, so a Panel's saved ranks and
structure are kept.

The companion draws the same lane cards, sized for a phone: the member's
name and model over its task, the same capped, self-following window, a tap
on the header to show every row, and Stop where the companion can control
the Team. Each lane row reaches it with its `dispatchID`, and the team
control carries a slim ledger, `dispatches`: per lane its id, lead and
member (ids and names), task id and title, status, times and whether it left
evidence, for the newest 24 lanes and every running one, never the lead's
brief. A companion paired with an older Mac gets neither, and draws the rows
inline as a Team's. Mac Remote also draws them inline. The gathering rule
itself (ChatTranscriptLanes, in ChatTranscriptLayout.swift) is shared by the
Mac and the companion.

## Ranks

Each seat has a `rank`: `boss`, `captain` or `member`. A Panel has exactly one
Boss and at most three Captains. New seats start as members, and a Panel
saved without a Boss makes its first seat the Boss. A rank shapes the prompt only, like a name: changing it keeps
the member's private history, and on a running Panel it applies at once with
a quiet notice. A client that sends no ranks (or no `structure`) keeps the
saved ones, so older clients can still edit a Panel's roster. Switching
between Team and Panel needs a stopped run. A Team stores ranks too but
ignores them.

Every seat reads the Panel rules and the roster with ranks. Leads also read
how to dispatch, wait and answer; the Boss reads that it has the final word on
assignments and gives you the combined answer; Captains read that they share
dispatch authority for the tasks they assign.

## Who runs

An untagged message to a Panel is for its leads. Send records them on the row
as `panelTo` (`[{id, name}]`), as it records a tag's chips, so a later rank
change never re-routes history. The leads start together; members stand by
and read the message as context ("Addressed to the Panel's leads …, not
you"). `@Name` tags still reach any seat directly, members included. An update
sent while the Panel works reaches the leads at their next step; members
working on a task carry on.

Nothing re-runs a lead automatically. A lead runs for your message, for a
teammate's `team_call`, or when a wait it chose itself settles. There is no
hop or dispatch budget; the Team's optional time and token limits still apply.

## Dispatching a task

`panel_dispatch(member, brief, task_id | task, wait?)` binds one task to one
member and starts only that member:

- The task is an existing `task_id` or a new title. It is assigned to the
  member, marked in progress and records the lead in `assignedBy`. A new task
  keeps the brief as its description.
- The member reads the task and brief first, labelled as a lead's assignment,
  not a user instruction. It never widens the member's permissions.
- Leads are never dispatched; they coordinate through `team_call` and the
  Blackboard. A member that is already working, failed, stopped or waiting
  for you is refused, and so is a task another member is working on now.
- The member's rows carry `dispatchID`. When its turn ends normally the lane
  closes and the task is completed, unless the member set it blocked or
  paused with `team_task_update`. A lane that fails or is stopped stays with
  the member, so Resume continues it. A lane is superseded when a new message
  moves on without it, and ends when its member is removed.
- `wait: true` ends the lead's turn at once and resumes it once with the
  member's reply, as `team_call` with `wait` does.

The Panel keeps a ledger of dispatches in the Team record (`dispatches`,
published only for a Panel; the newest 64 plus any still running). Each row
has the lead, the member, the task, the brief, its time and a status:
`queued`, `working`, `done`, `error`, `stopped`, `limit_reached`,
`superseded`, `removed` or `interrupted` (Chat closed while it ran).
Editing the roster while the Team is idle keeps the ledger, so earlier lane
and Fleet cards keep their task and status. A lane that was still open then
ends as `superseded`, and its member can be dispatched again.

## Scheduling and authority

`panel_assign(member, task_id | task, detail?)` assigns a task without starting
anyone; `member: ""` unassigns it. The Boss may move any task. A Captain may
move a task that is unassigned, already the new owner's or its own, or that it
assigned itself; only the Boss moves a task another lead or you assigned. Your
own reassignments on the task board still win. Members update the status and
pins of their own tasks but never create or claim one.

## Waiting and watching

A lead chooses how to follow the lanes it started:

- **Release and resume.** `team_status(waiting, member_ids=[…], wait_for=all|any)`
  ends the lead's turn; no model request runs while it waits. It resumes once,
  when every named member has settled (`all`, the default) or the first one has
  (`any`), with each member's latest reply since it was dispatched (about
  12,000 characters shared between them; `read_history` has the rest). Cyclic
  waits are refused, as for single waits.
- **Stay in the turn.** `panel_await(members?, seconds?)` blocks inside one tool
  call for up to 120 seconds (default 45). It returns as soon as a teammate
  messages the lead, you send an update, a watched member stops working, or the
  lead's settings change, naming every reason that holds, with each finished
  member's latest reply. Without `members` it watches the lanes this lead
  started that are running or have finished since it last looked. Watching is
  not progress in Task mode.
- **Talk to the lane.** `team_call` from a lead to a working member is read at
  that member's next step and cancels nothing. Steering a running lane is not
  counted against the Team's call allowance; calling an idle member is refused
  (dispatch it instead).

Members message leads with `team_call` (counted as Team calls are), never
other members, and cannot ask you directly: `team_status` offers them no
`needs_input`. A lead decides what to ask you.

## The one loop guard

Dispatching the same task to the same member with the same brief again, after
that member's last turn on it recorded no tool results, is refused with the
reason. Status, task, to-do, call and reaction tools do not count as tool
results. Everything else is left to the leads and to the Team's own guards
(three identical contributions pause the Team; eight identical refused calls in
a row park that member as failed).

## Verification

`RosterTests` (Packages/ProviderHubRemote) covers the picker's rank rules,
presets and the companion's version gate, and `PanelLaneTests` the shared
gathering rule and card status words; `test_chat_transcript_scroll.py`
keeps lane cards inside the transcript's redraw rules.
`test_chat_panel.py` runs real ChatService scheduling against scripted
providers: routing to the leads, dispatch and task completion, waits on
several members, await wake-ups on a finished lane and on a member's message,
member restrictions, refusals, the loop guard, scheduling, ranks from older
clients, the mid-run Team/Panel switch, and a Team whose behaviour is
unchanged by ranks.
