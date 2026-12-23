# Tasks board — host contract

The Tasks board ([chat_tasks.py](../Source/chat_tasks.py)) is the level above
Code's Teams: an Inbox of tasks the user wrote, the Teams the user put on the
board, and a feeder that posts given tasks to a Team as the user's own
message. A Team is an ordinary Code chat with a roster; the board never runs a
model and never reads a transcript to draw itself.

## Storage

- `chats/tasks.json` (atomic replace, `0600`): `{"version": 1, "limit",
  "teams", "inbox", "archive"}`. `teams` is board membership and order; an id
  that no longer loads is dropped. A damaged file is renamed aside
  (`tasks.json.damaged-*`) rather than overwritten.
- Inbox files: `chats/tasks/<task>/<ref>/<name>`, copied in with the message
  attachment checks (`chat_attachments.prepare_attachments`: 8 files, 8 MiB
  each, 20 MiB in all). A PDF needs `extractedText`, kept beside it as
  `<ref>.txt`. Giving a task moves the folder to `chats/<chat>/tasks/<task>/`;
  taking it back moves it home; deleting removes it. Deleting the chat removes
  its folder with the rest of the chat.
- A given task is a `teamTasks` row (chat_todos) with `source: "user"`,
  `delivery: {"state": "held"}` and optional `detail` / `references`. Rows a
  member makes carry `source: "member"`; rows Code's inspector adds carry
  `source: "user"` and no `delivery`. Neither is ever posted.
- Each Team chat's metadata line carries a small `board` key
  (`chat_tasks.header`: seats, `enabled`, `mode`, `status`, `failure`), written
  by `ChatStore.save` beside the schedule header and popped by `load`. Chats
  without a Team save none. `teamTasks` and the chat's own `folders` already
  live in that line, so a starting Host draws the whole board from
  `ChatStore.headers()`.

## By project

The Mac draws the board as one section per project
([ChatTasksProjects.swift](../Source/ChatTasksProjects.swift)). The projects are
Code's: the same folders and named projects, names and order. The Host says which
one each thing is in (`chat_tasks.Projects`): every Team, chat and Inbox task on
`tasks_board`, and every row of `tasks_archive`, has a `place`, the id of one of
the event's `projects` (`{id, name}`, only those in use, in Code's order). From a
Host without them the Mac works the grouping out itself. The Host stores an Inbox
task's optional `project`, the id of a named project, because two projects can
share a folder. `task_create` and `task_update` take it and set `workspace` to
that project's primary; `task_update` with `project: null` or another `workspace`
clears it. Rows without one omit the key.

- Each item is in one project, by the first of these that applies: the chat's
  named project, the repository its worktree was made from, its primary folder,
  or **No Folder**. An Inbox task goes by its `project`, then its folder; a folder
  that Code lists only as a named project's primary means that project.
- Drag a to-do onto another project's section or sidebar row to move it, or use
  **Move to** in its menu. Holding the drag over **No recent tasks** opens that list.
  Dropped on a Team's card, it goes to the Team instead.
- A section has the cards that need the user, then those working, queued and
  ready; then **To do**, the project's Inbox tasks; then one folded line for idle
  chats and finished work. A Team that is only idle keeps its card, so a task can
  be dropped on it. Sections never change order as work moves.
- The strip at the top lists what waits on the user in any project: an approval
  or question first, then a failed run, then a blocked or paused item. For a chat that is not
  a board Team the Mac takes this from Code (`ChatModel.standing`); a companion
  has the row's `asks` (`approval` or `question`), and does not show such a chat's
  failed run. With one project shown, the strip
  lists only the other projects' calls.
- The sidebar lists the projects with work, then the rest under **No recent
  tasks**. A click shows one project. That choice (`tasksWorkspaceFilter`) and the
  folded sections (`tasksFoldedProjects`) are saved on this Mac only.

An archive row keeps the folder and named project it was done in, so it stays in
its project when its chat is deleted. A row from before that goes by its chat,
or No Folder once the chat is gone.

A companion's `tasks` panel and its archive carry `projects` once, and each item's
`place` as an index into it, to spare the frame; the list takes at most a sixth of
it, and items past the cut go under **Other**. The iPhone and the Mac Remote draw
the same sections, strip and folded lines (`RemoteTasksBoard.sections`), and the
Mac Remote's rail lists the projects in place of the Inbox. With a Mac that sends
no `projects`, both draw the one list they did. To-dos move between projects on
the Mac only.

## Run an Inbox task in a worktree

On the host Mac, open a to-do's **Give to** menu and choose **A New Worktree…**.
Choose the Git repository, a local base branch or the current HEAD, and a model
or Team roster. Provider Hub pins the base commit, creates a branch and linked
worktree under its data directory, then posts the task and its references to a
new Team chat through the board's normal queue. The Team opens on the board.
Separate tasks use separate checkouts. The original checkout can have edits in
progress because its branch and files are untouched.

The chat records the task ID, repository, worktree, branch, and pinned commit.
If setup fails after checkout creation, the task and references stay in the
Inbox. Retry with the same repository and base to reuse an unchanged worktree.
Git worktrees and branches remain available after task completion or chat deletion.

## Events and commands

The wire shapes, commands, arguments and refusal texts are those of the
Tasks plan's section 15 (`tasks_board`, `tasks_archive`, `task_create`,
`task_update`, `task_give`, `task_take_back`, `task_delete`, `task_send_now`,
`team_create`, `team_folders`, `board_add`, `board_remove`, `board_order`,
`board_limit`, `tasks_archive`, `archive_clear`, `tasks_subscribe`).

- `ChatHost.handle` routes `chat_tasks.COMMANDS` to the board before any chat
  is resolved; `ChatHost.reject` answers their refusals with `tasks_board`
  carrying `request` and `notice`. A command's success answers with
  `tasks_board` carrying its `request` (and `created`); in process the call
  returns `{"created": <id>}` for `task_create`, `team_create`, and
  `task_run_worktree`. The launch command takes the Inbox task ID and revision,
  repository path, optional local base branch, approval mode, roster, and run settings.
- `tasks_board` is published only after a client sent `tasks_subscribe`, and
  then whenever it changes (diffed like `chats`, after `publish_summaries`).
  Command answers are always sent. It carries no `chat` key.
- `chats` rows are unchanged: board data never rides them.
- `tasks_board.activity` lists unpinned chats with Team assignments or member,
  shared, or solo to-dos. Active chats appear first. Idle chats appear for seven
  days after the last task update, checklist update, or recorded end of a run
  with tasks. Each lane gives its owner,
  current item, state, and completed/total count. The desktop Tasks pane links
  to the source chat. **View in Tasks** in the chat's Team inspector opens its
  task activity or its pinned Team board. Activity does not enrol a chat for
  delivery or count towards the board's run limit.

## The feeder

- A pass runs on the serial owner: after `task_give`, `task_run_worktree`, `task_create` with a
  Team, `board_add` and `board_limit`, and, through `dispatch_event`, after a
  chat's `state` / `branch_state` event, a `catalogue` event, `refresh` and
  Host start. Without `dispatch_event` (tests) wake-ups do nothing.
- A board Team is fed when it has held rows, is not active, has not failed,
  `chat_schedule.blocked()` gives no reason and, with a limit, fewer board
  Teams than the limit are active. Teams go in the order their oldest held
  row was given (`created`). A Team that cannot go is `queued` with that
  reason as `waitReason`, word for word.
- One message per Team per pass: `From the Tasks board:` and each held task,
  oldest first, as far as one message's own limits allow (8 files, 20 MiB,
  100,000 characters; the rest go next time). Image and file references go
  as attachments through Send's own intake; images are named, not attached,
  for a Team whose model cannot see them. If every task has an owner the
  message carries the composer's mention chips (UTF-16 offsets, checked by
  `chat_team.claimed`), so only those members take the turn.
- It goes through `ChatHost.handle({"command": "send" | "steer", …},
  tasks=[ids])`. The rows turn `{"state": "sent", "request"}` in memory first,
  so the send's own save records both; a refusal before the entry exists puts
  them back and is shown as `waitReason` until that chat's next state change.
  The entry carries `tasks`, which no client can set (`_tasks` is refused).
- The limit lives only in the feeder. A send the user types in Code is never
  refused or delayed by the board.

## Archive

`ChatHost.record` (every chat save) compares a board Team's completed rows with
the last ones it saw and appends new completions to the archive, newest first,
at most 500, before `MAX_COMPLETED_PER_OWNER` can drop them from the chat.
`archive_clear` empties it; cleared completions do not return.

## Per-chat folders

A chat may carry `folders`: up to 8 absolute directories beyond its primary
(`team_create` and `team_folders` set them). `chat_runtime.extra_roots` puts
them ahead of the primary's attached project folders in the system prompt and
the tool runner's roots, and `WorkspaceRunner` takes their writer gates.
Members, helpers and Side Chats use their owning chat's folders. A chat
without `folders` makes exactly the calls it made before.
