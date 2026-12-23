# Team in Chat

Team lets up to twelve model/account choices contribute to one Chat transcript,
including the current chat model.
To start one, click the model chip in the composer, beside Send, and press **+**
in its roster picker. Each seat has a name, a model, a reasoning effort and an
optional responsibility; a new seat is named after its model (numbered when that
name is taken) until you type a name of your own, and only models that can use
tools are offered. **Start Team** saves the roster.

The **Context per member** slider sits below **Effort** and works the same way.
Each stop sets the same token ceiling for all members. Each model's own context
window still applies. In the picker header, choose a **Work mode**, use the
bookmark icon to save, apply or delete presets on this device, or use the power
icon to turn Team off. **⋯** opens only the optional time and token limits for
the whole Team.

While a Team runs, its chip shows one
overlapping provider mark per member, the working ones ringed in their accent.
The iPhone and iPad companion opens the same picker from the same chip. The first member takes the
place of the chat's current model. There is no separate coordinator model or
extra inference request to manage the queue. Membership is saved with the chat.

A Team can also run as a **Panel**, where a Boss and Captains take your
messages and dispatch tasks to the other members. See
[Panel in Chat](chat-panel.md).

To follow a busy Team without reading its transcript, switch to **Lanes** (⌘3):
one lane for each member, and whatever needs you above the composer. See
[Lanes](chat-lanes.md).

## Contributions and continuation

Each new user message starts one contribution from each member together.
A contribution includes its model replies and tool calls. Finishing
normally means **Done**. A member may call `team_status` with:

| Outcome | Effect |
| --- | --- |
| `done` | Finish this contribution; do not queue another. This is the default. |
| `continue` | Supply a concrete `next_step` and resume independently as soon as this contribution is saved. |
| `waiting` | Supply `next_step` and exactly one `process_id` or `member_id`. Release the model until that dependency finishes; the host then resumes this member with its result. |
| `needs_input` | Supply the blocking question. Running peers finish their contributions, then the Team waits for a real user message. |

New Teams default to **Task** mode. Every 24 model/tool rounds the host saves a
quiet checkpoint in the same contribution. Tools and private history remain
available; no sign-off or renewed continuation choice is required. A normal
final reply still finishes that member's work. A checkpoint is not a spending
limit. There is no fixed lifetime contribution quota.

**One contribution** preserves the earlier behavior for discussions and reviews:
24 rounds, then up to two closing rounds with only `team_status` followed by a
tool-free reply. Explicit continuation resumes that member; without an outcome
the checkpoint pauses for a user message. Saved Teams without execution settings
keep this mode until reconfigured. Solo Chat and delegated helper limits are
unchanged.

Members run and resume independently; there is no wave barrier. Finished peers
remain finished. A real process/member dependency puts a member into **Waiting**.
No model polling requests run during that wait. Missing process records interrupt
the wait for review, and cyclic member waits are rejected. A new user message
supersedes a wait. Stop interrupts waiting members as well as active workers.
Reopening Chat marks old waits interrupted; process IDs are never rebound to
processes from a new worker.

Optional run settings bound elapsed minutes and cumulative reported input,
output and cache tokens across all members. The allowance begins on Send or
Resume; steering an active run does not reset it. Checks run before model
requests and tools, including after a queued request or approval. In-flight
requests may exceed a token limit; these are not prepaid reservations. Missing
usage pauses a configured token limit rather than silently treating it as zero.
Provider spending is not estimated or capped because these routes do not supply
consistent billing telemetry. The inspector reports the specific limit reason.
Once a Team turn ends, one quiet table lists the files its members changed
through patches, with line counts, who touched each file, and its diff on
expansion. Solo Chat turns
also reserve a closing reply instead of reporting the round limit as an error.
In One contribution mode, closing is bounded even if the model ignores the
tool restriction. Output limits still require explicit continuation. Three
identical consecutive contributions pause the Team for review. This bounded
comparison does not judge the meaning of prose or detect every unproductive
workflow.

A call the host refuses is answered with the reason, and sending it again
unchanged cannot help. The third identical refusal in a row (same tool, same
arguments, same reason) tells the model to change the call or do something else.
The eighth ends that member's contribution: it parks as failed with the refused
call as its reason, its peers keep working, and you can resume it or change its
model. Any other call, or one that succeeds, starts the count again. An action
that ran and failed is not a refusal, so a repeated test or poll is never cut
off. The same guard ends a solo turn or a helper with an error.

Optional tool arguments a model leaves empty count as not given. An outcome
whose findings, objective or next step is too long is still recorded, with that
text clipped to its limit; the tool result says what was clipped. The same
holds for its owned paths: more than 16 keeps the first 16, and a path over 300
characters is left out, since a cut path would name another file.

Parallel execution is the default for existing and new Teams, with the same
twelve-member cap. Model requests, file/search reads and transcript recall can
overlap. Patches and shell commands that may write take a cancellable FIFO gate
for the chosen workspace, including their approval wait. Workspace gates are
shared with other Chat turns in the same worker using that folder. Reads may
observe another member's edits; models are instructed to re-read current files
before changing them.

- A foreground command that can only read, such as `git status`, `rg` or
  `cd DIR && sed -n '1,40p' file`, does not queue. Anything Chat cannot prove
  read-only does.
- Any other foreground command stops holding the gate about ten seconds after it
  starts. It keeps running and its member still waits for the result; the others
  go on. Approval time does not count.
- Patches, and commands that name git, hold the gate until they finish.
- Background commands release the gate after launch.

Writes that a command makes after it gives up the gate still require the
members' normal path coordination, and two long commands in one folder can then
run at once: a build tool with its own lock, such as SwiftPM, queues itself;
another may not. `GATE_LEASE_SECONDS` in `chat_tools.py` sets the ten seconds,
and `None` keeps every command exclusive for its whole run.

A call queued for more than a second shows "Queued for the workspace · behind
Sol: swift build" as the live status and in the member's details. The holder is
named with its program and subcommand only, never the rest of the command, since
members of other chats in the folder read it. Finished tool rows record the time
spent queued (`gateWaitMs`, for calls that used the gate) and running
(`durationMs`).

## Addressing members

Type `@` in the composer to address members by name. A short list above the
composer shows each member's mark, name and model. Arrow keys move through it,
Return or Tab inserts the whole name, Escape closes it, and a click works too.
A tag that will reach a member is drawn in that member's provider accent, on a
chip of the same hue, in the composer and again in the sent message. A tag that
stays plain text addresses nobody.

A message that tags members runs only them, in the order they were first
tagged. The others stand by and read it as context, marked as addressed to
their peers. An untagged message still reaches every member. While the Team
works, a tagged update queues only its members, in tag order. Untagged members
keep working. One that is paused for a question, a stop or a run limit stands
by instead of holding back the tagged members, and so does one that asks a
question after the update; the question stays its next step until a message
addresses it. Tagging a peer in a reply does not schedule it; members use
`team_status(waiting, member_id=...)` for a real dependency, or `team_call` (below)
to put a peer to work. A member standing by cannot be waited on, and a wait on
one that later stands by resumes with that result.

## Calling a member back

A member can call another member back to work with `team_call`: to rework or
finish something that member owns when it is unfinished or not good enough, to
check in on work it depends on, to hand over a piece, or to ask for a review. A
call names the member (its ID or its name as typed), the request and one of the
reasons `rework`, `check_in`, `handoff` or `review`. The call is a row in the
transcript, under the caller, with the request in full.

- A member that is **done**, **standing by** or **waiting** is queued for a new
  contribution and reads the request first; its card says who called it and
  why. A waiting member's wait is paused while it answers, and it is told so,
  so it can declare the wait again if it still needs it.
- A **queued** or **continuing** member keeps its place and reads the request
  when it starts.
- A **working** member reads the request at its next model round. Nothing it
  is doing is cancelled. If its contribution ends before then, it is queued
  again for the call.
- A member that **failed**, was **stopped**, was **interrupted**, reached the
  run's allowance or is waiting for the **user's answer** cannot be called:
  only the user resumes those.

With `wait: true` the caller's contribution ends there and resumes with the
called member's reply, normally once that member has finished: a build it waits
for on the way is part of the work that was asked for. The reply is in sooner,
when the called member's turn ends, for a `check_in`, for a Panel lead that
then only waits for its lanes, and for a member that in turn waits for its
caller. The called member may therefore wait for its caller, and one that
answered a question can declare its earlier wait again. A wait for a member to
finish (`team_status(waiting, member_id=...)`) that would close a loop is still
refused. Without `wait`, the caller carries on and the reply joins the shared
transcript. A member's dependency result carries the peer's latest reply for
any member wait, not only after a call: about 12,000 characters, shared between
the replies delivered together. A reply that is cut says how long it is, how
much was left out and which source `read_history` returns in full.

A call is a teammate's request, never user input. The called member reads it
labelled as such and acts only within the user's latest request, its
responsibility and its permissions, saying so when the request conflicts with
them. Calls are not capped per run, per caller or per pair; the hub counts
them in `callCounts`, and the Team's time and token limits apply to called
contributions as to any other. While another member waits for the user's answer, a called member stays
queued until that answer arrives. A call still pending when a run ends, for
example after Stop, is read when that member next runs.

A tag starts the message or follows a space, an opening bracket or quote, a
comma, semicolon or asterisk, so an email address never addresses anyone. It
matches a member's whole name as written, except that ASCII letters may differ
in case: `@sol` reaches Sol, but other letters, and how an accent is encoded,
must match the name exactly. Choosing from the list always inserts the exact
name. A tag ends before another letter, mark, number or underscore, so
`@Opus 2` and `@Opus` can coexist, and tags inside code spans or fenced blocks
stay text. Member names must differ, ignoring case and how their accents are
encoded; in an older saved Team, names that differ only in the case of ASCII
letters are plain text.

Only the composer decides what is a tag. Each send carries the chips it drew,
and those chips are the routing record: a tinted tag always reaches its member,
an untinted one stays plain text, and a message sent without chips reaches the
whole Team. The worker never reads the text for tags, and its checks use no
Unicode case or normalization tables, so neither side's Unicode version can
change a tag. It keeps a chip only while its member is still in the Team under
exactly that name and model, over text that reads `@` and the name by the rule
above. Otherwise the composer drew from an outdated roster, so the worker
refuses the message before storing anything and resends the current roster;
Chat restores the draft and the tints correct themselves. Sent messages record
each tag's member, name, route and position, so a later rename or model change
never recolours history. Chat decodes rosters and transcripts character for
character, so a member's name and a recorded tag's position are exactly what
the worker compared. Text an input method is still composing is part of the
draft, so a send takes it as shown; a tag it completes is tinted once the
composition is committed. The composer's cases live in
`Source/test_chat_mentions_cases.json`; the tests also generate thousands of
messages full of awkward characters and check that the worker keeps every chip
the composer draws for them.

## Failed requests

Transient member request failures retry quietly, for up to five attempts total,
with cancellable waits of roughly 2, 5, 10 and 20 seconds. Only the provider
request is retried: completed tools and their recorded results are kept.
Authentication and invalid requests fail immediately. After exhaustion, that
member is parked while peers continue. One red warning line names the member;
expand it for error codes, raw errors and attempt timings. The inspector shows
the short reason. A new user message or Resume unfinished work can resume it.

A CLI turn that used its whole 19-minute budget is retried once, not four
times, on every CLI route. A CLI that fails sooner keeps the five attempts.

A reply the host cannot use is discarded and asked for again, up to twice, with
a note telling the model what went wrong. This covers an empty reply, a tool
call with invalid or cut-off arguments, and a reply that ended before its tool
call was finished, for example at the output limit. Nothing in a discarded
reply is executed or saved to the member's history.

A plan or usage limit is not transient, so it is not retried. The member makes
one request and is parked with the limit, its model and account, and the reset
time when the provider states one (`failureKind` and `retryAt` in the Team
record). A refusal only the user can settle (a Vibe login that is signed out,
has a failed payment or lost the model) is not retried either. Throttling, such
as a bare HTTP 429 or an overloaded server, still gets the five attempts. With
a known reset time the Team also holds that exact route and account, never the
whole provider, since some limits cover one model:

- A queued member on it is parked without a request, and a working one stops
  before its next request. Their reasons name the member that met the limit.
  The first member's warning line is the only one.
- A teammate or Panel lead waiting for a parked member is told the limit and
  the reset time. A call or dispatch to a member the hold covers is refused
  with the same facts.
- A new untagged message leaves those members parked, and one quiet line says
  who and until when. Tagging a member, starting it or resuming it lifts the
  hold and tries it once. Resume unfinished work does this for every parked
  member.

Without a stated reset time there is no hold, and each member finds out with
one request of its own. The Team never moves a member to another model or
account by itself.

The run setting `resumeAtReset` (on by default) tries parked members again by
itself. On the Mac it is the checkbox **Resume members when a usage limit
resets**, on the page the roster picker's **…** button opens; the phone and
Remote Mac neither show nor change it, and a Team keeps the choice it has
saved. About 30 seconds after the stated reset the hold is lifted, every member
parked behind it is queued on the same model and account, and one quiet line
names them. A reset less than a minute away is waited for once inside the
request instead of parking the member. With the setting off, a parked member
waits for a tag, Resume or a new message.

A parked member does not keep a run going. When the run has already ended, the
Chat Host starts one for the parked members alone at the reset
([chat_schedule.py](../Source/chat_schedule.py), `Scheduler._resume`). The time
is saved with the chat, so this survives a Host restart, and a reset the Mac
slept through is acted on at the first chance for up to a day. The Host waits,
as a scheduled message does, while sixteen chats are running or the checkout
has a branch operation in progress.

Nothing resumes by itself:

- after Stop, or while a member waits for the user's answer or the run is at
  its own limit;
- after a Host restart interrupted the run, since reopening Chat never restarts
  a Team;
- without a stated reset time;
- for a Panel task a lead has since given to someone else;
- more than three times in a row without a reply from the model. A reply, or
  the user starting the Team, clears that count.

Shell timeout accepts seconds; clearly millisecond values (1000–600000) are
converted and capped at five minutes. Invalid tool arguments remain ordinary
tool errors that the model can correct.

## Shared record, private model histories

Replies and tool rows show their member and model in the existing transcript.
The inspector shows status, next step and individual context usage. It uses
the existing native transcript, lazy stacks and text/table renderer.

Each member has its own native provider history, reasoning state and exact
model/account connection. Before each model round, the shared-context path
supplies short peer previews with author, route and source ID. Routine delivery
keeps the newest reply and tool/error notice per peer in that update, within a
6,000-byte UTF-8 preview budget. Replies have at most 240 preview bytes; tool
notices have at most 160 and use the tool summary rather than raw output.
Failed tools include a short error preview. Older and overflow records stay in
the saved transcript instead of filling later requests with a backlog.

Members choose which details to retrieve through `read_history` (with the source
ID), `search_history`, and the Blackboard tools. Full user messages and
corrections are never shortened by the preview budget. Explicit peer mentions
retain their existing bounded direct-delivery path and reference-only labels.
The member's own tool results, approvals and dependency outcomes are unchanged.
No model is asked to summarize the transcript in the background.

In-flight text and pending tool results stay out of peer context until their
checkpoint. The per-member cursor and unfinished source IDs are persisted
together, so a row finishing later is delivered once. Complete records remain
available for explicit recall, including anything omitted from a digest. Peer
output is reference material, never user authorization.

Members share the chat's source-linked decision notebook. `team_status` also
accepts bounded `objective`, `findings` and `owned_paths`; these are stored with the next step
and dependency as a per-member work record, and reintroduced after compaction.
Follow-up messages preserve the findings and record the latest request; members
can replace outdated notes. The record is reference data, not a path lock or permission.
Private model context is trimmed using the smaller of the provider's reported
window and the configured Team context ceiling (default 200,000 tokens);
unknown windows use at most 128,000. The inspector shows that effective ceiling.
Input budgeting reserves 15% plus output and saved notes. These are local budgeting
estimates, not a promise that a provider accepts every payload. When that high
watermark is crossed, trimming targets 60% of the effective window minus output
and notes, creating headroom for subsequent tool rounds. Complete tool cycles
and the newest unit remain intact; an individually oversized newest unit can
still exceed the target. The full visible transcript and notebook remain on disk.

CLI requests lacking native usage telemetry mark their input count as an
estimate. Activity details label it, reported gateway totals exclude it, and
Team usage is marked incomplete rather than claiming a measured token cost.
A configured Team token cap pauses when usage is unavailable; clearing that cap
is a user decision. Estimated input is retained separately for diagnostics.

Changing a member's model, account connection, effort, responsibility or
workspace archives that member's prior private history and starts a fresh
portable context. Rename-only changes retain it. If a connection or workspace
changes underneath a saved roster, Team asks for reconfiguration before running.
Turning Team off (from the picker's **⋯** menu, or by removing every seat but
one, which leaves the chat on that seat's model) retains the visible transcript
and resumes solo mode from its attributed public record. Normal model switching
is available again in solo mode, and the roster is kept: the solo picker offers
**Restore Team · N** to bring it back.

## Blackboard

Under the member list, the Team tab shows the chat's **Blackboard**: a small
shared board of pinned posts and reference files, modelled on TaskWraith's
blackboard but kept lean. The tab shows the eight most recently updated posts
(click a long post to expand it), a compact attachments strip and a field for
your own posts. The expand button opens a separate Blackboard window for that
chat, using the same views, with every post grouped by category and the full
attachments grid. The window follows its own chat, not the main selection.

A post has an author (a member, or you), a short key, a body, a category
(decision, fact, risk, do-not-repeat or note), its time and optionally a quoted
transcript entry, so a message or tool result can be pinned with a bounded
excerpt. Author chips use the member's provider accent. Members post with
`blackboard_post`, which replaces the same member's post with the same key,
remove posts with `blackboard_remove` and read full posts with
`blackboard_read`; each call is an expandable tool row in the transcript. A
member cannot remove your posts. You can remove any post from its context
menu. Posts are reference material, not verified facts, instructions or
permission; members are told to re-read files before relying on them.

The board holds at most 48 posts, 1,500 UTF-8 bytes per body and 24,000 bytes
of serialized posts. A full board refuses new posts until one is replaced or
removed; it never silently evicts. The byte total usually binds before the post
count, which is why a board can be full at twenty-odd posts. The digest header,
every `blackboard_post` and `blackboard_read` result and the full-board
refusal report the capacity used (posts and bytes), with a warning once either
reaches three quarters, and a refusal says how many bytes the post would have
added. A `blackboard_remove` for a key another member holds names that
member's `author_id`, which is what the call needs. Before every member request a digest is
projected ahead of the conversation, like the decision notebook: newest posts
first, bodies shortened to 400 bytes, at most 5,000 bytes of posts plus the
names of the twelve newest attachments and a count of any more. Older
attachments are listed, not removed; `blackboard_read` lists them all. It reserves space before context trimming,
is never saved into a member's history, and is replaced by a short notice when
it would exceed an eighth of the member's context. Helpers, Side Chats and a
solo chat's model are not offered the tools and cannot change the board; you
can still post in a solo chat, ready for when a Team is enabled.

Attachments sit in their own section. Every file you attach to a message is
listed automatically from its existing private copy. You can also add files of
any type (drop them on the board or use the paperclip; up to 24 items, 64 MiB
each, 256 MiB in total) and http/https links. Added files are copied into the
chat's private `blackboard` folder and deleted when removed from the board;
message originals are never touched.

Members inspect a listed board or message attachment with
`blackboard_read(attachment_id)`. IDs must belong to the current chat; arbitrary
paths, foreign IDs and symlinks are refused. Text reads are limited to 8 MiB
and return up to 200,000 UTF-8 bytes, with an explicit truncation notice.
PDFs use local PDFKit text extraction: at most the first 100 pages and 200,000
UTF-8 bytes, with a 15-second timeout and no OCR. PNG/JPEG/GIF/WebP images
reach image-capable members as original image content. Audio/video return
metadata and a preview-only notice; links are not fetched. Ownership metadata
is captured under the Team lock, then file reads and PDF extraction run outside
it so peers and controls remain responsive. Removal during a read may cause
the read to fail, or an already-open file may finish reading safely.

Members add files and links with a separate `blackboard_attach` tool, which
takes `paths` (relative to the chat's workspace) and/or `links` (`url`, optional
`title`). It has the same rights gate as the other Blackboard tools: only Team
members are offered it. A path must name a readable regular file inside the
workspace, under the file tools' own rules: no `..`, no absolute path
elsewhere, no symbolic link anywhere on the path, and no directories. Each file
is held to the chat attachment cap of 8 MiB and is copied at that moment into
the same private folder and thumbnail path as yours: a snapshot, not a live
link. Links must be http or https without credentials and are stored, never
fetched. One call adds at most four items and is all or nothing: one refused
item adds none. Every added item records its author, and its chip shows that
member's provider mark and name. A member removes only its own items, with
`blackboard_remove` and an `attachment_id`; it cannot remove yours or a peer's.
You can remove any added item. Each call is an expandable tool row, and the
member digest lists attachment names, authors and IDs (never private paths) so
peers can discover them and request their contents by ID.

Added items share one cap of 24 whoever adds them, and 256 MiB of file bytes
in total. Attachment bytes do **not** count toward the 24,000-byte board total:
that total bounds post text, which is what is projected into model context;
the digest lists attachment metadata; contents reach a member on demand through
`blackboard_read(attachment_id)` within the inspection bounds above.

Thumbnails are rendered off the main thread and cached as small PNGs (at most
360 pixels on a side) in that folder, then in memory: images use ImageIO,
video a filmstrip of five frames, audio a 200-bar peak waveform read with
AVAssetReader, and PDFs their first page. ImageIO decodes a truncated PNG, GIF
or JPEG without error, so their end markers are checked first. A file that
cannot be read, truncated or corrupt, keeps its glyph chip and nothing is
cached for it. Other files and links show a glyph, name and size.

The board is saved with the chat in the same atomic snapshot as the notebook
and is carried in each Team checkpoint, so a member's post survives a crash
mid-run. Your own changes are saved at once when idle and appended to the Team
checkpoint log during a run; during a solo turn, that turn's next save records
them. A failed save restores the previous board and
removes any copied files. `test_chat_blackboard.py` covers the store, caps,
commands, member tools and attachments (workspace escapes, caps, schemes and
removal rights), projection and recovery; `test_chat_model.py` drives the
Swift model through `blackboard` snapshots and correlated commands.
`test_chat_blackboard_media.py` makes real media at test time (WAV tone and
silence, a PNG, a one-page PDF and a five-frame H.264 clip) and runs the
thumbnail code on them. It checks the bounds, frame count and size, waveform
amplitude, PDF ink, graceful failure on truncated and corrupt files, cache
hits in memory and on disk, and that no render ran on the main thread.

## To-dos

Team, To-dos and Blackboard each have a disclosure control in the inspector.
The compact Team row shows the members; compact To-dos shows progress by lane;
and compact Blackboard shows the newest post. Blackboard attachments and its
full-board button remain available.

Each member card also has **Task** chips for shared ownership. A chip is a
rounded rectangle showing the task, its status in plain words and a pin count.
Members set status; the chip's rim carries it, red for blocked or paused and
green for completed, with pending and in progress neutral. Tasks can be
pending, in progress, blocked, paused or completed; one member may own
several. Unassigned tasks remain visible and can be claimed.

Drag a chip onto another member's card to reassign it, or onto Unassigned; the
card highlights while a drop will land. The chip's context menu also assigns,
and overrides the status for a task a stopped seat never closed. Opening a
chip shows who set its status and when, its **pinned context**, and the seats
it has passed through.

Pins link a task to context that already exists: a to-do, a Blackboard post
or file, or a transcript entry. A pin stores the reference and the label it
had when pinned, at most 12 per task. The user pins from the chip's popover;
members pass `pin` (or `unpin`) to `team_task_update`, and may pin to a task
they do not hold without claiming it. A member may remove its own pins, or
another member's on a task it holds; only the user removes the user's.
Reassigning a task records the seat it left and that seat's newest transcript
entry, so the popover links straight to the predecessor's work.

Members use `team_tasks_read` to inspect assignments, pins and hand-overs, and
`team_task_update` to create or claim a task, update their own task's status,
and pin context. User reassignment wins over a stale member update, and a task
whose member leaves the roster becomes unassigned. Task assignments are saved
with the chat and projected as reference data to Team members; a member is
shown the pins and hand-overs of its own tasks, and only a pin count for
others'. They are separate from the lists below. While the Team runs, a
member's `team_task_update` is saved as a checkpoint in the Team's log (see
[Persistence and verification](#persistence-and-verification)), not by rewriting the chat file, and
the Tasks board is told of the change at once.

Each member keeps its own to-do list with `todo_write`, modelled on Claude
Code's TodoWrite: every call sends the whole list, items are `pending`,
`in_progress` or `completed`, and a list holds at most one item in progress
(24 items, 200 characters each). `todo_write` with `list: "shared"` writes the
Team's shared list instead. Marking a shared item in progress claims it for
that member; each member can hold one claim, and a claim stays with its member
until the item's status changes. A shared write replaces the list for
everyone, so the host refuses one made from a copy older than the latest
revision and returns the current list to start from. `todo_read` shows one
member's list or every list. A solo chat has one list and only `todo_write`.

Lists are saved on the chat keyed by member ID, in the same snapshot and
Team checkpoint log as the Blackboard. A member's own list, and the shared
list, ride the same reference projection as the notebook: with every request
on most API routes, and on routes that keep a stable prefix (the CLIs among
them) again only when a list changes, after a model switch or after compaction. A replacement model for a member therefore starts
from the list its predecessor left. Peers' lists are not projected. Turning
Team on gives a solo chat's list to the first member; turning it off returns
that member's list to the chat. The Team tab shows each member's list with its
progress, and the shared list, between the member rows and the Blackboard.
The phone shows the same lists in its Team tab.
`test_chat_todos.py` covers validation, claims, stale shared writes,
persistence, resume after a model switch and every route type.

## Reactions

Members and you can leave one emoji on a message, iMessage tapback style. A
member calls `react_to_message` with an emoji (any single emoji; the tool
names the six tapbacks ❤️ 👍 👎 😂 ‼️ ❓ as examples), optionally an
`entry_id` for a peer's reply or an earlier user message, and `remove` to
withdraw. Without an ID it lands on your latest message. Members are told to
react now and again when it fits, for acknowledgement, agreement, amusement,
mild annoyance or fun, never on every message and never instead of working,
answering or recording a decision. A member cannot react to its own reply,
and reactions go on messages only, never on tool rows or notices. Successful
calls appear only as reactions on their target messages; their tool records
stay in saved history without adding transcript rows or speaker headers.
Failed calls still show their error. Reactions do not count as progress
evidence in Task mode.

You react from a message's context menu (**React** offers the six tapbacks)
or by clicking an existing reaction chip to add yours or withdraw it. One
reaction per author per message: a new emoji replaces the old one, and a
message holds at most sixteen. Reactions are drawn as small capsules grouped
by emoji, naming the first reactor and any others ("Dave + 2 more 👍"), hanging
off the bottom trailing corner of your bubble or sitting in a quiet row under
a reply, which stays a section, never a bubble. Hovering names everyone who
reacted; on narrow panes the chips stack so they stay within the message.
They are saved on the entry itself, so
they share the chat's atomic save and the Team checkpoint log, reach the
window as an ordinary entry update and survive reopening. They are
presentation only: nothing projects them into any model's context, and they
are never read as approval, status or instructions. `test_chat_reactions.py`
covers emoji validation, the bounded store, the member tool and the user
command.

## Live activity

While a Team works, the live activity strip above the composer lists each
working, continuing or waiting member on its own line with what it is doing
now, read from its newest row: "Sol Running `swift build`", "Luna Editing
main.swift", "MiniMax Thinking…". It answers the question a long run of
interleaved tool rows otherwise hides (is anyone still working, and on what)
without a generic "Working…"; click a line to jump to that member's current
row. With four or more members active the strip collapses to counts by state
("3 working · 2 waiting"), each with the provider icon of every member it
counts; the chevron lists them line by line again. See
[Chat](chat.md#files-and-commands) and [Fleets](chat-fleet.md#the-activity-strip).

## Permissions and interruptions

All members have workspace tools, background process tools, recall/notebook tools and
`team_status`. They inherit Manual, Accept Edits or YOLO from the chat. Approvals
are queued one at a time and identify the requesting member and approval ID.
Allow or Deny resolves only that request; denial is returned to that member as
a denied tool result. Waiting for an approval of a patch or of a command that may
write holds the workspace write gate, while other members can continue model
work, reads and read-only commands.
Team members cannot recursively delegate or add members.

Background processes retain member attribution in the shared Processes tab.
By default, all members share sixteen slots for running processes in the chat.
Existing Teams keep any lower saved limit. The host allows up to
128 running processes across all chats. Extra launches preserve a first
slot for active peers where capacity permits. Each member has its own output
cursor, so one member reading a process cannot consume another's unread output.
Process completion wakes registered waits. Stopping Team leaves background
processes running; stop them from Processes, delete the chat, or quit Chat.

**Stop Team** cancels every active request/tool, approval wait and queued write.
**Resume unfinished work** schedules incomplete members only; completed members
are not replayed. A question needs a composer reply, not Resume. Sending a new
message while work is active preserves the run. Every active member receives it
before its next model request, after its current tool outcomes are recorded.
Members that already finished are queued for the next wave. Steering preserves
the original contribution and continuation identities; Stop still cancels all work.

Stop on one member's card reaches a member that is working, waiting or about
to start. A working member's request is cancelled. One that waits or is queued
is marked stopped where it stands: it keeps its place for Resume or Start, and
a peer waiting for it is told it was stopped. When the rest of the Team then
finishes, the run ends as finished and the app says so; only Stop Team ends a
run as stopped. A run the repeat guard paused for review ends as needing
attention. Starting one member after a run reached its allowance starts that
member on a new allowance; the members the last run left parked stay parked.

Reopening Chat does not restart Team automatically. Recorded successful
contributions retain their outcome and queue position. A Team whose last record
had already finished it, or paused it for your answer, reopens in that state
even if Chat closed before the run's closing snapshot. Interrupted tool calls
receive an uncertainty result instructing the member to inspect the workspace
before retrying; a host cannot prove whether an external side effect happened
immediately before a crash. A provider failure, including HTTP 429, pauses only
that member; healthy peers can finish their work and explicit continuations.
HTTP 429 is retried first; a plan or usage limit is not (see
[Failed requests](#failed-requests)). When healthy work finishes, the Team
shows the failed member for review or Resume. Persistence failures stop all
members because their shared journal can no longer be trusted to record work.
For the Codex CLI route, a pending host call can outlive its native turn during
a checkpoint pause. If `turn/steer` confirms there is no active turn, the host
starts a fresh thread and replays the recorded call, result and new user input
in the same request. It does not answer the stale RPC or require a Retry. Other
steering errors still surface normally.

## Editing a running Team

The model chip still opens the roster picker while the Team works; its footer
says that changes land at each member's next safe point, and **Save Team**
applies them. You can change a member's
model/account, effort, name and responsibility, remove a member, add one within
the member cap, and change run settings. A finite running time or token limit
can be reduced but cannot be increased or removed; measured usage and elapsed
time are not reset. Team cannot be turned off, or cut to one seat, mid-run;
Stop it first.

The roster is accepted at once, and each member changes at its own safe
boundary, the one steering already uses: the top of its next model round.

- A member that is not working changes immediately. This includes one in
  Error, Done, standing by, Waiting, paused for a question, or paused at a
  checkpoint.
- A working member's change waits, and its row reads **Applying…** (or
  **Removing…**). A model request in flight is cancelled; its streamed text
  stays in the transcript. A tool that is running is never cancelled. It
  finishes and records its real result first, including any patch or shell
  command holding the workspace gate. A pending approval or a tool still queued
  for the gate is retired promptly without executing the old action; a late
  approval callback is rejected.
- Calls from the same reply that had not started are recorded in that
  member's archived history as not executed. They never run.

A model, account, effort or responsibility change keeps the member's slot: the
same member ID, so its transcript rows, `@Name` routing and peers waiting on it
still point at it. One quiet notice records it, such as
"Kimi (Kimi For Coding) was replaced by Kimi (Grok 4.7) by the user". The previous
private history is archived. The new model starts from portable visible records
only, including the slot's own earlier rows and failure. It never receives
another provider's reasoning, signatures or pending calls. It then resumes the
slot's work at once: a member in Error, or one cut short by the change,
continues the current request or its recorded next step. Done, standing-by,
waiting and question states are kept. A rename alone applies immediately, even
mid-request. If the run ends before the edit, the idle edit keeps a failed member
resumable, and **Resume unfinished work** continues it on the new model.

Removing a working member waits for its boundary in the same way. Its recorded
rows stay in the transcript, and a peer waiting on it resumes with a
"member removed" result. An added member starts on the current request at once,
subject to the usual request gate. While a removal is pending, the leaving
member still counts towards the cap. Names must stay distinct throughout, so a
pending member's current name is not available to others until its change lands.

Saving again while a change is pending replaces it. Returning a member to its
current settings cancels the change, and its work continues uninterrupted unless
its model request was already cancelled. The roster is published when an edit
is accepted and again as each change lands. A message drawn from the previous
roster is refused before anything is stored, and its draft is restored. Stop
discards pending changes with a notice. The roster, any pending change, and
the checkpoint that lands it are saved together. If Chat quits mid-change, it
reopens with the previous settings for that member and a notice, never a
partly applied roster. `test_chat_team_live_edit.py` covers these cases.

## Persistence and verification

The chat's atomic JSONL snapshot stores a Team record and individual member
records; private histories are excluded from UI state and sidebar headers.
While running, an adjacent `<chat-id>.team-log` appends changed public rows,
one member's private history, all member statuses, queue metadata and decision notes. Every
checkpoint is flushed and synced. A terminal reply and its scheduling outcome
share one checkpoint, with contribution IDs preventing duplicate settlement.
New public rows, including peer rows still streaming, are checkpointed in their
original append order so persisted index cursors retain their meaning after a
crash. Unfinished rows remain unavailable to peer model context until recorded.
The log folds into an atomic snapshot at 32 MiB and when the Team pauses/finishes.
The growing transcript and other members' private histories are not rewritten
for every tool call. Saved attachments remain in the existing chat directory.

Recovery replays sequence-checked records once and ignores an incomplete trailing
append. An invalid complete record fails closed and its source remains available
for recovery. Journals and snapshots use the existing chat identity checks and
reject symlink paths. No new database, web view or service is needed.
The UI receives `activeMemberIDs` for all currently working members, alongside
the compatible `activeMemberID` naming the most recently started one still
working. Every member retains its own `status`, `contributionID`, `usage` and
`context`; histories stay private. Streaming identity uses each working member's
latest row in its live contribution, even when another member appends a row.

`test_chat_team.py` exercises real ChatService scheduling against scripted
providers: a full roster, long continuation, fairness, private reasoning and
account isolation, shared recall, serialized approvals/edits, Stop/steer,
failures, context checkpoints and crash recovery. `test_chat_model.py` runs the
actual Swift model to check correlated configuration, cross-chat isolation,
member attribution, contribution streaming identity and resume controls. The
`test_chat_team_parallel.py` uses barriers to prove model/read overlap, FIFO
write and approval ownership, shared-record delivery across cursor holes,
concurrent notebook writes, Stop/steer fan-out, isolated failures and recovery
with two pending tool calls. The full native app is typechecked alongside the repository Python suite. Live
provider behaviour still depends on each model following the Team tool contract.
